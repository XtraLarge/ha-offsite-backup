#!/usr/bin/env bash
# snapshot_path_test.sh — Snapshot-Quelle mit path (Unterordner), 1.18.0.
#
# Hintergrund: Der PBS-Datastore liegt im Wurzel-Dataset ZPool und wurde
# deshalb live (ohne Snapshot) kopiert. Lief dabei ein PBS-Backup oder eine GC,
# war die Offsite-Kopie nicht stimmig. Jetzt kann eine Snapshot-Quelle mit path
# auf einen Unterordner begrenzt werden. Gefahr dabei: Unter-Datasets sind im
# Snapshot des Eltern-Datasets leere Ordner, rsync --delete wuerde ihre Daten
# am Ziel loeschen. Deshalb bricht der Lauf in diesem Fall vor dem ersten
# Snapshot ab.
#
# DIESER TEST PRUEFT (nachgebildetes zfs)
#   1. snapshot_subpath: leer, absolut, relativ, = Mountpoint, ausserhalb,
#      Praefix-Falle (/ZPoolX), '..', '//', abschliessender Schraegstrich
#   2. snapshot_children_guard: ganzes Wurzel-Dataset -> Abbruch, Unterordner
#      ohne Unter-Datasets -> ok, Unter-Dataset genau am Ordner -> Abbruch,
#      legacy/none ignoriert, zfs-Fehler -> Abbruch
#   3. QUELLCODE-GUARDS: Pruefschleife steht VOR dem Anlegen der Snapshots und
#      bricht mit exit 1 ab; Hauptschleife kopiert aus SNAP_DIR mit Unterpfad
#      und prueft, dass er im Snapshot existiert
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="$REPO_ROOT/offsite-backup/scripts/backup_nas.sh"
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

for fn in snapshot_subpath snapshot_children_guard join_path resolve_strict_dir; do
  grep -q "^${fn}() {" "$TARGET" || { echo "FAIL [setup] $fn fehlt in $TARGET"; exit 1; }
done

LIB="$WORK/lib.sh"
{
  echo 'run_root() { "$@"; }'
  extract snapshot_subpath
  extract snapshot_children_guard
  extract join_path
  extract resolve_strict_dir
} > "$LIB"

# --- 1. snapshot_subpath -------------------------------------------------------
sp() { # mp path -> "rc|ausgabe"
  local out rc
  out="$(bash -c "set -euo pipefail; source '$LIB'; snapshot_subpath \"\$1\" \"\$2\"" _ "$1" "$2" 2>/dev/null)"; rc=$?
  printf '%s|%s' "$rc" "$out"
}
check_sp() { # name mp path erwartet
  local got; got="$(sp "$2" "$3")"
  if [[ "$got" == "$4" ]]; then ok "subpath" "$1"; else bad "subpath" "$1: erwartet '$4', bekommen '$got'"; fi
}
check_sp "leer = ganzes Dataset"        /ZPool ""                 "0|"
check_sp "absolut unter Mountpoint"     /ZPool /ZPool/PBS/NAS     "0|PBS/NAS"
check_sp "absolut mit Schraegstrich"    /ZPool /ZPool/PBS/NAS/    "0|PBS/NAS"
check_sp "relativ"                      /ZPool PBS/NAS            "0|PBS/NAS"
check_sp "gleich Mountpoint"            /ZPool /ZPool/            "0|"
check_sp "Mountpoint mit Schraegstrich" /ZPool/ /ZPool/PBS        "0|PBS"
check_sp "ausserhalb"                   /ZPool /Other/PBS         "1|"
check_sp "Praefix-Falle /ZPoolX"        /ZPool /ZPoolX/PBS        "1|"
check_sp "'..' absolut"                 /ZPool /ZPool/PBS/../x    "1|"
check_sp "'..' relativ"                 /ZPool ../etc             "1|"
check_sp "'.' relativ"                  /ZPool ./PBS              "1|"
check_sp "'//'"                         /ZPool PBS//NAS           "1|"
check_sp "Mountpoint / absolut"         /      /tmp/x             "0|tmp/x"
check_sp "Mountpoint / leer"            /      ""                 "0|"

# --- 2. snapshot_children_guard ------------------------------------------------
# zfs-Attrappe: "zfs list -H -o name,mountpoint -r -t filesystem <ds>" -> $STUB_DIR/list
cat > "$WORK/zfs" <<'EOF'
#!/usr/bin/env bash
[[ -f "$STUB_DIR/fail" ]] && exit 1
cat "$STUB_DIR/list"
EOF
chmod +x "$WORK/zfs"

guard() { # ds srcdir -> rc
  STUB_DIR="$WORK" PATH="$WORK:$PATH" bash -c "set -euo pipefail; source '$LIB'; snapshot_children_guard \"\$1\" \"\$2\"" _ "$1" "$2" >/dev/null 2>&1
}
printf 'ZPool\t/ZPool\nZPool/BackupPC\t/ZPool/BackupPC\nZPool/Image\t/ZPool/Image\nZPool/VMGuest\t/ZPool/VMGuest\nZPool/old\tlegacy\nZPool/swap\tnone\n' > "$WORK/list"
if ! guard ZPool /ZPool; then ok "guard" "ganzes Wurzel-Dataset mit Unter-Datasets -> Abbruch"; else bad "guard" "Wurzel-Dataset ohne path wurde zugelassen"; fi
if guard ZPool /ZPool/PBS/NAS; then ok "guard" "Unterordner ohne Unter-Datasets -> ok"; else bad "guard" "PBS/NAS faelschlich abgewiesen"; fi
if guard ZPool /ZPool/PBS/NAS/; then ok "guard" "Unterordner mit Schraegstrich -> ok"; else bad "guard" "PBS/NAS/ faelschlich abgewiesen"; fi
if ! guard ZPool /ZPool/Image; then ok "guard" "Unter-Dataset genau am Ordner -> Abbruch"; else bad "guard" "Ordner = Unter-Dataset zugelassen"; fi
if guard ZPool /ZPool/Imagefoo; then ok "guard" "Praefix-Falle /ZPool/Imagefoo -> ok"; else bad "guard" "/ZPool/Imagefoo faelschlich abgewiesen"; fi
if ! guard ZPool /ZPool/BackupPC/pc; then ok "guard" "Ordner IM Unter-Dataset (/ZPool/BackupPC/pc) -> Abbruch"; else bad "guard" "Ordner im Unter-Dataset zugelassen (wuerde veralteten Unterbau kopieren)"; fi
printf 'ZPool/BackupPC\t/ZPool/BackupPC\n' > "$WORK/list"
if guard ZPool/BackupPC /ZPool/BackupPC; then ok "guard" "Dataset ohne Unter-Datasets (bisheriger Fall) -> ok"; else bad "guard" "bisherige BackupPC-Quelle abgewiesen"; fi
printf 'rpool/ROOT\t/\nrpool/ROOT/var\t/var\n' > "$WORK/list"
if guard rpool/ROOT /tmp; then ok "guard" "Dataset auf /, Ordner /tmp ohne Unter-Dataset -> ok"; else bad "guard" "/tmp unter / faelschlich abgewiesen"; fi
if ! guard rpool/ROOT /; then ok "guard" "Dataset auf / ganz kopieren mit Unter-Dataset -> Abbruch"; else bad "guard" "/ mit Unter-Dataset zugelassen"; fi
if ! guard rpool/ROOT /var/log; then ok "guard" "Ordner im Unter-Dataset /var -> Abbruch"; else bad "guard" "/var/log im Unter-Dataset zugelassen"; fi
printf 'ZPool\t/ZPool\nZPool/old\tlegacy\nZPool/swap\tnone\n' > "$WORK/list"
if guard ZPool /ZPool; then ok "guard" "legacy/none-Mountpoints ignoriert"; else bad "guard" "legacy/none faelschlich gewertet"; fi
touch "$WORK/fail"
if ! guard ZPool /ZPool/PBS/NAS; then ok "guard" "zfs-Fehler -> Abbruch statt stillem Durchwinken"; else bad "guard" "zfs-Fehler wurde ignoriert"; fi
rm -f "$WORK/fail"

# --- 3. Quellcode-Guards ---------------------------------------------------------
line_of() { grep -n -F -- "$1" "$TARGET" | head -1 | cut -d: -f1; }
L_CHECK="$(line_of 'snapshot_children_guard "$C_DS"')"
L_CREATE="$(line_of 'run_root zfs snapshot "${ds}@${SNAPSHOT_PREFIX}_${SNAP_TS}"')"
if [[ -n "$L_CHECK" && -n "$L_CREATE" && "$L_CHECK" -lt "$L_CREATE" ]]; then
  ok "quelle" "Pruefung (Z. $L_CHECK) vor dem Anlegen der Snapshots (Z. $L_CREATE)"
else
  bad "quelle" "Pruefung fehlt oder steht nach dem Anlegen der Snapshots ($L_CHECK/$L_CREATE)"
fi
if sed -n "${L_CHECK},$((L_CHECK+3))p" "$TARGET" | grep -q 'exit 1'; then
  ok "quelle" "Pruefung bricht mit exit 1 ab"
else
  bad "quelle" "Pruefung bricht nicht ab"
fi
if grep -q -F 'SNAP_DIR="$(resolve_strict_dir "$MP/.zfs/snapshot/$SNAP" "$S_SUB")"' "$TARGET" \
   && grep -q 'run_rsync_parallel "$SNAP_DIR/"' "$TARGET" \
   && grep -q 'run_rsync "$SNAP_DIR/"' "$TARGET"; then
  ok "quelle" "Hauptschleife kopiert aus SNAP_DIR mit Unterpfad (parallel und seriell)"
else
  bad "quelle" "Hauptschleife nutzt den Unterpfad nicht"
fi
if grep -q -F '"$MP/.zfs/snapshot/$SNAP/"' "$TARGET"; then
  bad "quelle" "alter Aufruf ohne Unterpfad noch vorhanden"
else
  ok "quelle" "kein Aufruf ohne Unterpfad mehr"
fi
if grep -q -F 'resolve_strict_dir "$C_BASE" "$C_SUB"' "$TARGET" \
   && grep -q -F 'C_BASE="$C_MP/.zfs/snapshot/${SNAPSHOT_PREFIX}_${SNAP_TS}"' "$TARGET" \
   && grep -q -F 'snapshot_children_guard "$C_DS" "$C_DIR"' "$TARGET"; then
  ok "quelle" "Vorabpruefung: streng aufgeloest, bei Fortsetzung im aufbewahrten Snapshot, Guard auf Live-Pfad"
else
  bad "quelle" "Vorabpruefung ohne strenge Aufloesung bzw. ohne Snapshot bei Fortsetzung"
fi

# --- 4. resolve_strict_dir (echte Ordner und Links, ohne root) -------------------
R="$WORK/r"; mkdir -p "$R/snap/PBS/NAS" "$R/live/data" "$R/snap/real"
ln -s "$R/live/data" "$R/snap/LINK"
ln -s real "$R/snap/rel"
rs() { bash -c "set -euo pipefail; source '$LIB'; resolve_strict_dir \"\$1\" \"\$2\"" _ "$1" "$2" 2>/dev/null; }
if [[ "$(rs "$R/snap" PBS/NAS)" == "$R/snap/PBS/NAS" ]]; then ok "strikt" "normaler Unterordner"; else bad "strikt" "normaler Unterordner abgewiesen"; fi
if [[ "$(rs "$R/snap" "")" == "$R/snap" ]]; then ok "strikt" "leerer Unterpfad = Basis"; else bad "strikt" "Basis abgewiesen"; fi
if [[ "$(rs / tmp)" == "/tmp" ]]; then ok "strikt" "Basis / + tmp -> /tmp"; else bad "strikt" "Basis / falsch behandelt"; fi
if [[ "$(rs / "")" == "/" ]]; then ok "strikt" "Basis / ohne Unterpfad -> /"; else bad "strikt" "Basis / ohne Unterpfad falsch"; fi
if ! rs "$R/snap" LINK >/dev/null; then ok "strikt" "absoluter Link nach draussen -> Abbruch"; else bad "strikt" "Link nach draussen zugelassen"; fi
if ! rs "$R/snap" rel >/dev/null; then ok "strikt" "relativer Link im Snapshot -> Abbruch"; else bad "strikt" "relativer Link zugelassen"; fi
if ! rs "$R/snap" fehlt >/dev/null; then ok "strikt" "fehlender Ordner -> Abbruch"; else bad "strikt" "fehlender Ordner zugelassen"; fi
touch "$R/snap/datei"
if ! rs "$R/snap" datei >/dev/null; then ok "strikt" "Datei statt Ordner -> Abbruch"; else bad "strikt" "Datei zugelassen"; fi
L_DONE="$(line_of 'if resume_is_done "src" "$C_DEST"; then')"
L_RES="$(line_of 'resolve_strict_dir "$C_BASE" "$C_SUB"')"
if [[ -n "$L_DONE" && -n "$L_RES" && "$L_DONE" -lt "$L_RES" ]]; then
  ok "quelle" "Vorabpruefung ueberspringt bereits fertige Quellen (Fortsetzung)"
else
  bad "quelle" "Vorabpruefung prueft auch fertige Quellen ($L_DONE/$L_RES)"
fi
if bash -n "$TARGET"; then ok "syntax" "backup_nas.sh"; else bad "syntax" "backup_nas.sh"; fi

echo
if (( fails > 0 )); then echo "$fails Fehler"; exit 1; fi
echo "Alle Pruefungen bestanden"
