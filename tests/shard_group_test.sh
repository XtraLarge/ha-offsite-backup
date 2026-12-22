#!/usr/bin/env bash
# Gruppierte Teile beim parallelen Abgleich (1.20):
#  * der Block "Shard-Gruppen" ist in backup_nas.sh und restore_nas.sh wortgleich
#  * group_shards gruppiert erst ab SHARD_GROUP_MIN Geschwistern, nach dem ersten Byte
#  * shard_filters waehlt mit echtem rsync genau die Verzeichnisse a/c* aus,
#    auch bei Sonderzeichen; --delete wirkt nur innerhalb der Gruppe
#  * run_rsync_parallel (Backup) spiegelt eine Quelle mit Gruppen exakt und
#    maskiert o+x nur fuer einen BackupPC-Pool
# Mit Gegenproben: ohne Maskierung des Sonderzeichens bzw. ohne "- *" muss die
# Pruefung anschlagen.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
BACKUP="$HERE/../offsite-backup/scripts/backup_nas.sh"
RESTORE="$HERE/../offsite-backup/scripts/restore_nas.sh"
command -v rsync >/dev/null 2>&1 || { echo "FAIL [setup] rsync fehlt"; exit 1; }
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
FAILS=0
ok() { echo "[OK ] $*"; }
bad() { echo "[FAIL] $*"; FAILS=$((FAILS + 1)); }
check() { local msg="$1"; shift; if "$@"; then ok "$msg"; else bad "$msg"; fi; }

block_of() { awk '/^# >>> Shard-Gruppen/{on=1} on{print} /^# <<< Shard-Gruppen/{exit}' "$1"; }
block_of "$BACKUP" > "$T/b.blk"; block_of "$RESTORE" > "$T/r.blk"
check "Block in backup_nas.sh vorhanden" grep -q '^group_shards() {' "$T/b.blk"
check "Block in beiden Skripten wortgleich" cmp -s "$T/b.blk" "$T/r.blk"
check "Block in restore_nas.sh vor dem ersten Aufruf definiert" bash -c \
  '[ "$(grep -n "^group_shards() {" "$1" | cut -d: -f1)" -lt "$(grep -n "| group_shards)" "$1" | cut -d: -f1)" ]' _ "$RESTORE"

lib() { printf 'set -euo pipefail\nSHARD_GROUP_MIN=%s\n' "$1"; sed '/^SHARD_GROUP_MIN=/d' "$T/b.blk"; }
gs() {   # Schwelle, dann Zeilen -> Teile (eine Zeile, Leerzeichen-getrennt)
  local min="$1"; shift
  lib "$min" > "$T/lib.sh"
  printf '%s\n' "$@" | bash -c 'source "$1"; group_shards' _ "$T/lib.sh" | tr '\n' ' ' | sed 's/ $//'
}

# --- group_shards ----------------------------------------------------------------
check "unter der Schwelle unveraendert" [ "$(gs 1024 x/01 x/02 y/a)" = "x/01 x/02 y/a" ]
check "ab der Schwelle nach erstem Byte gruppiert" [ "$(gs 3 x/01 x/02 x/11 y/a y/b)" = "x//0 x//1 y/a y/b" ]
check "Schwelle je Verzeichnis der Tiefe 1" [ "$(gs 2 x/01 x/02 y/a)" = "x//0 y/a" ]
check "Schwelle 0 schaltet ab" [ "$(gs 0 x/01 x/02 x/11)" = "x/01 x/02 x/11" ]
check "ungueltige Zeilen ignoriert" [ "$(gs 2 '' noslash /abs x/ x/y/z q/1 q/2)" = "q//1 q//2" ]
check "Gruppenschluessel kollidiert nicht mit echtem Pfad" bash -c '[[ "$1" == *//* ]]' _ "$(gs 1 a/b)"
# Byteweise: ein Mehrbyte-Zeichen ergibt eine Gruppe je erstem Byte (wie rsync vergleicht)
check "Mehrbyte-Namen byteweise gruppiert" [ "$(gs 1 "x/äa" "x/äb")" = "$(printf 'x//\303')" ]

# --- shard_filters mit echtem rsync ---------------------------------------------
SRC="$T/src"; mkdir -p "$SRC/a"
for d in 0a 0b 1a '*x' '?y' '[z' '\w' ' s' .h; do mkdir -p "$SRC/a/$d/sub"; echo "$d" > "$SRC/a/$d/sub/f"; done
echo top > "$SRC/a/0file"; echo top2 > "$SRC/a/top"
prep_dst() {
  rm -rf "$T/dst"; mkdir -p "$T/dst/a/0a" "$T/dst/a/0c" "$T/dst/a/1z" "$T/dst/a/*q"
  echo stale > "$T/dst/a/0a/stale"; echo old > "$T/dst/a/0c/old"; echo keep > "$T/dst/a/1z/keep"
  echo keepq > "$T/dst/a/*q/k"; echo alt > "$T/dst/a/0file"; echo zz > "$T/dst/a/zz"
}
group_run() {   # c [filter...] (ohne Filter: shard_filters)
  local c="$1"; shift; local f=()
  if (($#)); then f=("$@"); else mapfile -t f < <(bash -c 'source "$1"; shard_filters "$2"' _ "$T/lib.sh" "$c"); fi
  rsync -aHAX -W --numeric-ids --delete "${f[@]}" "$SRC/a/" "$T/dst/a/"
}
lib 1024 > "$T/lib.sh"

prep_dst; group_run 0
check "Gruppe 0: 0a/0b uebertragen" bash -c '[ -f "$1/a/0a/sub/f" ] && [ -f "$1/a/0b/sub/f" ]' _ "$T/dst"
check "Gruppe 0: Altlasten in der Gruppe geloescht (0a/stale, 0c)" bash -c '[ ! -e "$1/a/0a/stale" ] && [ ! -e "$1/a/0c" ]' _ "$T/dst"
check "Gruppe 0: andere Gruppen unberuehrt (1a fehlt, 1z bleibt)" bash -c '[ ! -e "$1/a/1a" ] && [ -f "$1/a/1z/keep" ]' _ "$T/dst"
check "Gruppe 0: Dateien direkt in a/ unberuehrt" bash -c '[ "$(cat "$1/a/0file")" = alt ] && [ -f "$1/a/zz" ]' _ "$T/dst"

prep_dst; group_run '*'
check "Gruppe '*': nur *x, *q (fehlt in der Quelle) geloescht" bash -c \
  '[ -f "$1/a/*x/sub/f" ] && [ ! -e "$1/a/*q" ] && [ ! -e "$1/a/0b" ] && [ ! -e "$1/a/?y" ] && [ -f "$1/a/1z/keep" ]' _ "$T/dst"
# Gegenprobe: ohne Maskierung waehlt "/**/" alles aus und loescht fremde Gruppen
prep_dst; group_run '*' -f '+ /**/' -f '+ /**/**' -f '- *'
check "Gegenprobe: unmaskiertes '*' greift auf fremde Gruppen" bash -c '[ ! -e "$1/a/1z" ] || [ -e "$1/a/0b" ]' _ "$T/dst"
dirs_of() { find "$1" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | LC_ALL=C sort | tr '\n' '|'; }
export -f dirs_of
for pair in '?|?y' '[|[z' '\|\w' ' | s' '.|.h'; do
  c="${pair%%|*}"; d="${pair#*|}"
  prep_dst; group_run "$c"
  want="$(printf '%s\n' 0a 0c 1z '*q' "$d" | LC_ALL=C sort | tr '\n' '|')"
  check "Gruppe '$c': genau ihr Verzeichnis, sonst nichts" bash -c \
    '[ "$(dirs_of "$1/a")" = "$2" ] && [ -f "$1/a/$3/sub/f" ] && [ -f "$1/a/0a/stale" ] && [ -f "$1/a/0c/old" ]' \
    _ "$T/dst" "$want" "$d"
done
# Gegenprobe: ohne "- *" werden auch fremde Gruppen uebertragen
prep_dst; group_run 0 -f '+ /0*/' -f '+ /0*/**'
check "Gegenprobe: ohne '- *' auch fremde Gruppen" [ -e "$T/dst/a/1a" ]

# --- run_rsync_parallel (Backup) mit Gruppen ---------------------------------------
extract() { awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" {on=1} on{print} on && /^}/{exit}' "$BACKUP"; }
cat > "$T/ssh" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 && "$1" == -* ]]; do case "$1" in -p|-o|-c|-i|-l) shift 2 ;; *) shift ;; esac; done
shift
exec "$@"
EOF
chmod +x "$T/ssh"
{
  echo 'set -euo pipefail'
  echo 'run_root() { "$@"; }'
  echo 'reset_ssh_master() { :; }'
  echo 'resume_is_done() { return 1; }'
  echo 'resume_mark_done() { :; }'
  printf 'SSH_CMD=%q\nSSH_CMD_NOCTL=%q\n' "$T/ssh" "$T/ssh"
  echo 'OFFSITE_USER=u OFFSITE_HOST=box RSYNC_PARALLEL_JOBS=3 RSYNC_IO_TIMEOUT=60'
  echo 'RSYNC_MAX_RETRIES=0 RSYNC_RETRY_SLEEP=0 RSYNC_RETRY_BACKOFF=1 STATUS_INTERVAL=1'
  echo 'RSYNC_OPTS=(-aHAX -W --numeric-ids --mkpath --delete-delay --timeout=60 --info=none)'
  echo 'RSYNC_PRIO=()'
  block_of "$BACKUP"
  extract run_rsync
  extract run_rsync_parallel
} > "$T/blib.sh"
check "run_rsync_parallel extrahiert" grep -q 'group_shards)' "$T/blib.sh"

P="$T/pbs"; R="$T/remote/pbs"
for d in 0000 0001 00ff 0100 a000 ffff; do mkdir -p "$P/.chunks/$d"; echo "c$d" > "$P/.chunks/$d/chunk"; done
mkdir -p "$P/ns/ConAction/ct/111/2026-12-21T00:00:00Z"; echo idx > "$P/ns/ConAction/ct/111/2026-12-21T00:00:00Z/index.json.blob"
echo gc > "$P/.gc-status"; : > "$P/.lock"; echo x > "$P/.chunks/0000/exe"; chmod 0755 "$P/.chunks/0000/exe"
mkdir -p "$R/.chunks/0000" "$R/.chunks/0002" "$R/ns/Old/x"
echo stale > "$R/.chunks/0000/gone"; echo stale > "$R/.chunks/0002/gone"; echo old > "$R/ns/Old/x/y"
out="$(SHARD_GROUP_MIN=4 bash -c 'source "$1"; SHARD_GROUP_MIN=4; run_rsync_parallel "$2/" "$3"' _ "$T/blib.sh" "$P" "$R" 2>&1)"; rc=$?
check "PBS-artig: rc=0" [ "$rc" = 0 ] || printf '%s\n' "$out" | tail -n 8 | sed 's/^/      | /'
check "PBS-artig: Gruppen gemeldet (.chunks -> 0, a, f; ns/ConAction einzeln)" bash -c 'grep -q "4 Shards zu übertragen (3 davon gruppiert)" <<<"$1"' _ "$out" \
  || grep "Shards zu" <<<"$out" | sed 's/^/      | /'
check "PBS-artig: Gruppen-Teile im Protokoll" bash -c 'grep -q "Shard fertig: .chunks/0\*" <<<"$1" && grep -q "Shard fertig: ns/ConAction" <<<"$1"' _ "$out"
check "PBS-artig: Altlasten in Gruppen geloescht (0000/gone, 0002)" bash -c '[ ! -e "$1/.chunks/0000/gone" ] && [ ! -e "$1/.chunks/0002" ]' _ "$R"
rm -rf "$R/ns/Old"   # Tiefe-2-Altlast ausserhalb einer Gruppe raeumt das Backup bewusst nicht (wie bisher)
check "PBS-artig: Ziel = exakter Spiegel" diff -r "$P" "$R"
check "PBS-artig: kein Pool -> Modes 1:1 (o+x bleibt)" [ "$(stat -c %a "$R/.chunks/0000/exe")" = 755 ]
check "PBS-artig: keine Pool-Haertung gemeldet" bash -c '! grep -q "BackupPC-Pool erkannt" <<<"$1"' _ "$out"

# Abgrenzung der Gruppen-Teile: mit einem Stream nacheinander und Dateiliste
# (--out-format) muss a000/chunk erst NACH dem Teil .chunks/0* kommen; ohne
# Filter uebertraege der erste Gruppen-Teil schon alles.
R2="$T/remote/pbs2"
out="$(bash -c 'source "$1"; SHARD_GROUP_MIN=4; RSYNC_PARALLEL_JOBS=1; RSYNC_OPTS+=(--out-format=%n); run_rsync_parallel "$2/" "$3"' _ "$T/blib.sh" "$P" "$R2" 2>&1)"
pos="$(awk '/Shard fertig: \.chunks\/0\*/{g=1} /^a000\/chunk$/{print (g ? "nach" : "vor"); exit}' <<<"$out")"
check "Gruppen-Teil 0 uebertraegt nur seine Verzeichnisse" [ "$pos" = nach ]
check "Rueckholung haengt die Gruppen-Filter an" bash -c \
  'grep -q "mapfile -t flt < <(shard_filters \"\$g_c\")" "$1" && grep -q -- "--delete \${flt\[@\]+\"\${flt\[@\]}\"}" "$1"' _ "$RESTORE"

B="$T/bpc"; RB="$T/remote/bpc"
mkdir -p "$B/cpool/00/aa" "$B/pc/host1/5"; echo p > "$B/cpool/00/aa/f"; chmod 0445 "$B/cpool/00/aa/f"; echo a > "$B/pc/host1/5/attrib"
out="$(bash -c 'source "$1"; run_rsync_parallel "$2/" "$3"' _ "$T/blib.sh" "$B" "$RB" 2>&1)"; rc=$?
check "BackupPC-artig: rc=0, ohne Gruppen" bash -c '[ "$2" = 0 ] && grep -q "2 Shards zu übertragen$" <<<"$1"' _ "$out" "$rc"
check "BackupPC-artig: Pool-Haertung aktiv (0445 -> 0444)" bash -c \
  '[ "$(stat -c %a "$1/cpool/00/aa/f")" = 444 ] && grep -q "BackupPC-Pool erkannt" <<<"$2"' _ "$RB" "$out"

echo
if (( FAILS > 0 )); then echo "$FAILS Fehler"; exit 1; fi
echo "Alle Pruefungen bestanden"
