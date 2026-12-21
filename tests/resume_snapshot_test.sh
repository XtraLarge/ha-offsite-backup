#!/usr/bin/env bash
# resume_snapshot_test.sh — Fortsetzung auf demselben Snapshot (1.16.0).
#
# Hintergrund: Im Etappen-Modus (1.15.0) verwarf jede Pause den ZFS-Snapshot,
# und die naechste Etappe musste alle 162 Pool-Teile von vorn vergleichen
# (Etappe 2 am 2026-12-11: 13 min, 0 Dateien uebertragen, nur Vergleich).
# Jetzt bleiben Snapshot und Merkliste der fertigen Teile erhalten.
#
# DIESER TEST PRUEFT (nachgebildetes zfs, ohne echte Snapshots)
#   1. ohne Stand                    -> neuer Stand, Zustandsdatei geschrieben
#   2. gueltiger Stand + Snapshot    -> Fortsetzung mit demselben SNAP_TS
#   3. Snapshot fehlt                -> verworfen, Merkliste geleert
#   4. Stand zu alt                  -> verworfen
#   5. Quellen geaendert             -> verworfen
#   6. Quelle schon fertig           -> ihr Snapshot wird nicht mehr gebraucht
#   7. Merkliste: exakter Vergleich ("cpool/1" != "cpool/10"), Zaehler
#   8. QUELLCODE-GUARDS: resume_init vor dem Aufraeumen, Aufraeumen behaelt den
#      Fortsetzungs-Snapshot, Shard-Schleife ueberspringt/merkt, Abschluss
#      verwirft den Stand nur bei Erfolg; Pfad identisch zu api.py
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="$REPO_ROOT/offsite-backup/scripts/backup_nas.sh"
API="$REPO_ROOT/offsite-backup/api.py"
fails=0
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

ok()   { echo "OK   [$1] $2"; }
bad()  { echo "FAIL [$1] $2"; fails=$(( fails + 1 )); }

extract() {
  awk -v name="$1" '
    $0 ~ "^"name"\\(\\) \\{" { on=1 }
    on { print }
    on && /^}/ { exit }
  ' "$TARGET"
}

command -v jq >/dev/null || { echo "FAIL [setup] jq fehlt (wird fuer den Test gebraucht)"; exit 1; }
if ! grep -q '^resume_init() {' "$TARGET"; then
  echo "FAIL [setup] resume_init fehlt in $TARGET"; exit 1
fi

LIB="$WORK/lib.sh"
{
  echo 'run_root() { "$@"; }'
  echo 'SNAPSHOT_PREFIX=pre_rsync'
  echo 'RESUME_MAX_AGE="${RESUME_MAX_AGE:-518400}"'
  echo 'RESUME=0'
  for fn in resume_sources_hash resume_is_done resume_mark_done resume_done_count resume_finish \
            resume_prepare_dir snapshot_still_needed resume_init; do
    extract "$fn"
  done
} > "$LIB"

# zfs-Attrappe: "zfs list -H -o name <snap>" -> 0, wenn <snap> in $STUB_DIR/snaps steht
cat > "$WORK/zfs" <<'EOF'
#!/usr/bin/env bash
last="${!#}"
grep -qxF -- "$last" "$STUB_DIR/snaps" 2>/dev/null
EOF
chmod +x "$WORK/zfs"

SRC_A='[{"dataset":"ZPool/BackupPC","path":"","dest":"ZPool/BackupPC","snapshot":true,"parallel":true},{"dataset":"","path":"/x","dest":"x","snapshot":false,"parallel":false}]'
SRC_B='[{"dataset":"ZPool/BackupPC","path":"","dest":"ZPool/BackupPC","snapshot":true,"parallel":true}]'
SRC_2='[{"dataset":"ZPool/A","path":"","dest":"A","snapshot":true,"parallel":true},{"dataset":"ZPool/B","path":"","dest":"B","snapshot":true,"parallel":false}]'

run() { # SOURCES_JSON snippet -> stdout
  STUB_DIR="$WORK" PATH="$WORK:$PATH" SOURCES_JSON="$1" RESUME_DIR="$WORK/state" \
    OFFSITE_USER="${T_USER:-u1}" OFFSITE_HOST="${T_HOST:-box.example}" OFFSITE_PORT=23 OFFSITE_PATH="${T_PATH:-/home}" \
    bash -c "set -euo pipefail; source '$LIB'; $2" 2>&1
}

hash_of() { printf '%s\n%s@%s:%s:%s\n' "$1" u1 box.example 23 /home | sha256sum | cut -d' ' -f1; }
write_state() { # ts created sources
  mkdir -p "$WORK/state"
  printf 'snap_ts=%s\ncreated=%s\nsources=%s\n' "$1" "$2" "$(hash_of "$3")" > "$WORK/state/state"
}
NOW="$(date +%s)"
TS="2026-12-11_06-48-09"

# 1) ohne Stand
rm -rf "$WORK/state"; : > "$WORK/snaps"
out="$(run "$SRC_A" 'resume_init >/dev/null; echo "R=$RESUME TS=$SNAP_TS"')"
if [[ "$out" =~ R=0\ TS=[0-9]{4}-[0-9]{2}-[0-9]{2}_ ]] && grep -q '^snap_ts=' "$WORK/state/state"; then
  ok neu "ohne Stand: neuer Stand angelegt ($out)"
else bad neu "erwartet R=0 + Zustandsdatei, erhalten '$out'"; fi

# 2) gueltiger Stand + Snapshot vorhanden
write_state "$TS" "$NOW" "$SRC_A"; printf 'shard:ZPool/BackupPC|cpool/00\n' > "$WORK/state/done"
echo "ZPool/BackupPC@pre_rsync_$TS" > "$WORK/snaps"
out="$(run "$SRC_A" 'resume_init >/dev/null; echo "R=$RESUME TS=$SNAP_TS N=$(resume_done_count)"')"
[[ "$out" == "R=1 TS=$TS N=1" ]] && ok fortsetzung "gleicher Snapshot-Stand, Merkliste erhalten" \
  || bad fortsetzung "erwartet 'R=1 TS=$TS N=1', erhalten '$out'"

# 3) Snapshot fehlt
write_state "$TS" "$NOW" "$SRC_A"; printf 'shard:ZPool/BackupPC|cpool/00\n' > "$WORK/state/done"
: > "$WORK/snaps"
out="$(run "$SRC_A" 'resume_init >/dev/null; echo "R=$RESUME N=$(resume_done_count)"')"
[[ "$out" == "R=0 N=0" ]] && ok snapshot-fehlt "verworfen, Merkliste geleert" || bad snapshot-fehlt "erhalten '$out'"

# 4) zu alt
write_state "$TS" "$(( NOW - 600000 ))" "$SRC_A"; echo "ZPool/BackupPC@pre_rsync_$TS" > "$WORK/snaps"
out="$(run "$SRC_A" 'resume_init >/dev/null; echo "R=$RESUME"')"
[[ "$out" == "R=0" ]] && ok zu-alt "Stand aelter als RESUME_MAX_AGE verworfen" || bad zu-alt "erhalten '$out'"

# 5) Quellen geaendert
write_state "$TS" "$NOW" "$SRC_A"
out="$(run "$SRC_B" 'resume_init >/dev/null; echo "R=$RESUME"')"
[[ "$out" == "R=0" ]] && ok quellen "geaenderte Quellen verwerfen den Stand" || bad quellen "erhalten '$out'"

# 6) Quelle schon fertig -> Snapshot nicht mehr noetig
write_state "$TS" "$NOW" "$SRC_A"; printf 'src|ZPool/BackupPC\n' > "$WORK/state/done"; : > "$WORK/snaps"
out="$(run "$SRC_A" 'resume_init >/dev/null; echo "R=$RESUME TS=$SNAP_TS"')"
[[ "$out" == "R=1 TS=$TS" ]] && ok quelle-fertig "fertige Quelle braucht keinen Snapshot mehr" || bad quelle-fertig "erhalten '$out'"

# 6b) jq scheitert -> Stand gilt als nicht fortsetzbar (Fail-safe)
write_state "$TS" "$NOW" "$SRC_A"; : > "$WORK/state/done"; echo "ZPool/BackupPC@pre_rsync_$TS" > "$WORK/snaps"
mkdir -p "$WORK/jqfail"; printf '#!/usr/bin/env bash\nexit 3\n' > "$WORK/jqfail/jq"
chmod +x "$WORK/jqfail/jq"
out="$(STUB_DIR="$WORK" PATH="$WORK/jqfail:$WORK:$PATH" SOURCES_JSON="$SRC_A" RESUME_DIR="$WORK/state" \
  bash -c "set -euo pipefail; source '$LIB'; resume_init >/dev/null; echo R=\$RESUME" 2>&1)"
[[ "$out" == "R=0" ]] && ok jq-fehler "scheitert jq, wird nicht fortgesetzt (Fail-safe)" || bad jq-fehler "erhalten '$out'"

# 5b) Ziel geaendert (Codex-Befund P1 PR #18) -> verworfen.
#     Stand wird vom Code selbst angelegt; danach aendert sich NUR das Ziel.
ziel_case() { # T_HOST T_PATH -> R
  rm -rf "$WORK/state"; : > "$WORK/snaps"
  local ts
  ts="$(run "$SRC_A" 'resume_init >/dev/null; echo "$SNAP_TS"')"
  echo "ZPool/BackupPC@pre_rsync_$ts" > "$WORK/snaps"
  T_HOST="$1" T_PATH="$2" run "$SRC_A" 'resume_init >/dev/null; echo "R=$RESUME"'
}
out="$(ziel_case box.example /home)"
[[ "$out" == "R=1" ]] && ok ziel "Kontrolle: gleiches Ziel wird fortgesetzt" || bad ziel "Kontrolle erhalten '$out'"
out="$(ziel_case other.example /home)"
[[ "$out" == "R=0" ]] && ok ziel "anderer Storage-Box-Host verwirft den Stand" || bad ziel "erhalten '$out'"
out="$(ziel_case box.example /home/neu)"
[[ "$out" == "R=0" ]] && ok ziel "anderer Zielpfad verwirft den Stand" || bad ziel "erhalten '$out'"

# 6c) zwei Snapshot-Quellen, Pause in der ersten (Codex-Befund P2 PR #18):
#     beide Snapshots existieren (vorab angelegt) -> Fortsetzung
write_state "$TS" "$NOW" "$SRC_2"; printf 'shard:A|x/00\n' > "$WORK/state/done"
printf 'ZPool/A@pre_rsync_%s\nZPool/B@pre_rsync_%s\n' "$TS" "$TS" > "$WORK/snaps"
out="$(run "$SRC_2" 'resume_init >/dev/null; echo "R=$RESUME N=$(resume_done_count)"')"
[[ "$out" == "R=1 N=1" ]] && ok zwei-quellen "Pause in Quelle 1 behaelt den Stand (beide Snapshots da)" || bad zwei-quellen "erhalten '$out'"

# 6d) Verzeichnis nicht anlegbar (z. B. Nicht-root-User, Codex-Befund PR #18):
#     Lauf geht ohne Fortsetzung weiter statt abzubrechen
: > "$WORK/blocker"
out="$(TMPDIR="$WORK" STUB_DIR="$WORK" PATH="$WORK:$PATH" SOURCES_JSON="$SRC_A" RESUME_DIR="$WORK/blocker/sub" \
  bash -c "set -euo pipefail; source '$LIB'; resume_init; echo \"R=\$RESUME\"" 2>&1 | tail -n 1)"
warn="$(TMPDIR="$WORK" STUB_DIR="$WORK" PATH="$WORK:$PATH" SOURCES_JSON="$SRC_A" RESUME_DIR="$WORK/blocker/sub" \
  bash -c "set -euo pipefail; source '$LIB'; resume_init" 2>&1 | grep -c 'nicht beschreibbar' || true)"
[[ "$out" == "R=0" && "$warn" == "1" ]] && ok verzeichnis "nicht beschreibbares Verzeichnis: Warnung, Lauf geht weiter" \
  || bad verzeichnis "erhalten '$out' / Warnungen $warn"
grep -q 'run_root chown "$(id -u):$(id -g)" "$RESUME_DIR"' "$TARGET" \
  && ok verzeichnis "Nicht-root-User: Verzeichnis wird per run_root uebereignet" || bad verzeichnis "kein chown fuer Nicht-root-User"

# 6e) zwei Quellen auf demselben Dataset (Codex-Befund PR #18): Snapshot bleibt,
#     bis beide fertig sind
SRC_S='[{"dataset":"ZPool/A","path":"","dest":"A1","snapshot":true,"parallel":false},{"dataset":"ZPool/A","path":"","dest":"A2","snapshot":true,"parallel":false}]'
rm -rf "$WORK/state"; mkdir -p "$WORK/state"; : > "$WORK/state/done"
out="$(run "$SRC_S" 'resume_mark_done src A1; snapshot_still_needed ZPool/A && echo noch || echo frei; resume_mark_done src A2; snapshot_still_needed ZPool/A && echo noch || echo frei' | tr '\n' ' ')"
[[ "$out" == "noch frei " ]] && ok geteilt "geteilter Snapshot bleibt bis zur letzten Quelle" || bad geteilt "erhalten '$out'"
grep -q 'if snapshot_still_needed "$S_DATASET"; then' "$TARGET" \
  && ok geteilt "Quellen-Schleife loescht nur ungebrauchte Snapshots" || bad geteilt "Schleife prueft geteilte Snapshots nicht"

# 7) Merkliste exakt
rm -rf "$WORK/state"; mkdir -p "$WORK/state"; : > "$WORK/state/done"
out="$(run "$SRC_A" 'resume_mark_done "shard:P" "cpool/10"; resume_is_done "shard:P" "cpool/1" && echo A || echo a; resume_is_done "shard:P" "cpool/10" && echo B || echo b; resume_is_done "shard:Q" "cpool/10" && echo C || echo c; resume_done_count' | tr '\n' ' ')"
[[ "$out" == "a B c 1 " ]] && ok merkliste "exakter Vergleich, Zaehler stimmt" || bad merkliste "erhalten '$out'"

# 8) Quellcode-Guards
l_init="$(grep -n '^resume_init$' "$TARGET" | head -1 | cut -d: -f1)"
l_clean="$(grep -n 'Gefundene \${SNAPSHOT_PREFIX}-Snapshots vor Cleanup' "$TARGET" | head -1 | cut -d: -f1)"
[[ -n "$l_init" && -n "$l_clean" ]] && (( l_init < l_clean )) \
  && ok guard "resume_init (Z. $l_init) vor dem Aufraeumen (Z. $l_clean)" || bad guard "resume_init fehlt oder steht nach dem Aufraeumen"
grep -q 'Behalte Snapshot für die Fortsetzung' "$TARGET" && ok guard "Aufraeumen behaelt den Fortsetzungs-Snapshot" \
  || bad guard "Aufraeumen behaelt den Fortsetzungs-Snapshot nicht"
grep -q 'resume_is_done "shard:\$RESUME_SRC_KEY"' "$TARGET" && grep -q 'resume_mark_done "shard:\$RESUME_SRC_KEY"' "$TARGET" \
  && ok guard "Shard-Schleife ueberspringt und merkt Teile" || bad guard "Shard-Schleife ohne Merkliste"
fin_block="$(awk '/^if \(\( FINAL_RC == 0 \)\); then/{on=1} on{print} on&&/^fi/{exit}' "$TARGET")"
[[ "$fin_block" == *resume_finish* ]] && [[ "$(grep -c 'resume_finish$' "$TARGET")" == "1" ]] \
  && ok guard "Stand wird nur bei Erfolg verworfen" || bad guard "resume_finish nicht (nur) im Erfolgszweig"
l_pre="$(grep -n '^# Alle benoetigten Snapshots VOR dem ersten Transfer' "$TARGET" | cut -d: -f1)"
l_loop="$(grep -n '^for ((i=0; i<NUM_SRC; i++)); do' "$TARGET" | cut -d: -f1)"
[[ -n "$l_pre" && -n "$l_loop" ]] && (( l_pre < l_loop )) && [[ "$(grep -c 'run_root zfs snapshot' "$TARGET")" == "1" ]] \
  && ok guard "alle Snapshots werden vor der Quellen-Schleife angelegt (nur dort)" \
  || bad guard "Snapshots nicht (nur) vor der Quellen-Schleife angelegt"
nas_dir="$(grep -m1 -oE 'RESUME_DIR="\$\{OFFSITE_RESUME_DIR:-[^}]+\}"' "$TARGET" | sed -E 's/.*:-([^}]+)\}"/\1/')"
api_dir="$(grep -m1 -oE '^REMOTE_RESUME_DIR = "[^"]+"' "$API" | sed -E 's/.*"([^"]+)"/\1/')"
[[ -n "$nas_dir" && "$nas_dir" == "$api_dir" ]] && ok guard "Fortsetzungs-Pfad identisch ($nas_dir)" \
  || bad guard "Pfad NAS '$nas_dir' != api.py '$api_dir'"

if (( fails > 0 )); then echo "$fails Fehler"; exit 1; fi
echo "Alle Faelle gruen"
