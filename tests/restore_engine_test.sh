#!/usr/bin/env bash
# Test der Rueckhol-Maschine (offsite-backup/scripts/restore_nas.sh) ohne ZFS,
# Proxmox und Storage Box: zfs, pct, docker, pgrep und der SSH-Transport fuer
# rsync sind Attrappen, die "Storage Box" ist ein lokales Verzeichnis.
# Geprueft werden die Sicherheitsregeln: Plan-Pruefung, Backup-Sperre, Dienste
# vor der Uebertragung gestoppt, Sicherungs-Snapshot vor der ersten Aenderung,
# exakter Spiegel, Fortsetzung, Zurueckrollen, Aufraeumen, Fehlerfaelle.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ENGINE="${RESTORE_ENGINE:-$HERE/../offsite-backup/scripts/restore_nas.sh}"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
FAILS=0
ok() { echo "[OK ] $*"; }
bad() { echo "[FAIL] $*"; FAILS=$((FAILS + 1)); }
check() { local msg="$1"; shift; if "$@"; then ok "$msg"; else bad "$msg"; return 1; fi; }

FAKE="$T/fake"; mkdir -p "$FAKE" "$T/mnt" "$T/state" "$T/run" "$T/pve/lxc" "$T/ct"
export FZ_DB="$T/zfs.db" T

# --- Attrappen ------------------------------------------------------------
cat > "$FAKE/zfs" <<'EOF'
#!/usr/bin/env bash
db="$FZ_DB"
mnt_of() { awk -F'\t' -v n="$1" '$1==n{print $2}' "$db"; }
exists() { [[ -n "$(mnt_of "$1")" ]]; }
cmd="$1"; shift
case "$cmd" in
  list)
    t=filesystem; o=name; r=0; d=""; names=()
    while (($#)); do case "$1" in -H|-p) ;; -t) t="$2"; shift ;; -o) o="$2"; shift ;; -r) r=1 ;; -d) d="$2"; shift ;; *) names+=("$1") ;; esac; shift; done
    if [[ "$t" == snapshot ]]; then
      all="$(while IFS=$'\t' read -r n m; do for s in "$m"/.zfs/snapshot/*; do [[ -d "$s" ]] && echo "$n@${s##*/}"; done; done < "$db")"
      if ((${#names[@]})); then grep -qxF -- "${names[0]}" <<<"$all" && { echo "${names[0]}"; exit 0; }; exit 1; fi
      [[ -n "$all" ]] && echo "$all"; exit 0
    fi
    if ((${#names[@]})); then
      n="${names[0]}"; exists "$n" || exit 1
      if ((r)); then
        awk -F'\t' -v n="$n" -v d="$d" '{ if ($1==n) print $1; else if (index($1, n"/")==1) { rest=substr($1, length(n)+2); if (d=="" || index(rest,"/")==0) print $1 } }' "$db"; exit 0
      fi
      if [[ "$o" == name ]]; then echo "$n"; else printf '%s\t%s\n' "$n" "$(mnt_of "$n")"; fi; exit 0
    fi
    if [[ "$o" == name,mountpoint ]]; then cat "$db"; else cut -f1 "$db"; fi; exit 0 ;;
  get)
    prop="${*: -2:1}"; n="${*: -1}"
    exists "$n" || exit 1
    case "$prop" in mountpoint) mnt_of "$n" ;; available) echo "${FZ_AVAIL:-1000000000000}" ;;
      mounted) if grep -qxF -- "$n" "$T/unmounted" 2>/dev/null; then echo no; else echo yes; fi ;; *) echo - ;; esac; exit 0 ;;
  create)
    n="${*: -1}"; exists "$n" && exit 1
    path=""; IFS=/ read -ra parts <<<"$n"
    for part in "${parts[@]}"; do
      path="${path:+$path/}$part"
      if ! exists "$path"; then pm="$(mnt_of "${path%/*}")"; m="$pm/${path##*/}"; mkdir -p "$m"; printf '%s\t%s\n' "$path" "$m" >> "$db"; fi
    done; exit 0 ;;
  snapshot)
    s="$1"; n="${s%@*}"; sn="${s#*@}"; m="$(mnt_of "$n")"; [[ -n "$m" ]] || exit 1
    [[ -e "$m/.zfs/snapshot/$sn" ]] && { echo "dataset already exists" >&2; exit 1; }
    mkdir -p "$m/.zfs/snapshot/$sn"
    find "$m" -mindepth 1 -maxdepth 1 ! -name .zfs -exec cp -a {} "$m/.zfs/snapshot/$sn/" \;
    echo "snapshot $s" >> "$T/events"; exit 0 ;;
  destroy)
    r=0; [[ "$1" == -r ]] && { r=1; shift; }; n="$1"
    if [[ "$n" == *@* ]]; then m="$(mnt_of "${n%@*}")"; [[ -d "$m/.zfs/snapshot/${n#*@}" ]] || exit 1
      rm -rf "$m/.zfs/snapshot/${n#*@}"; rmdir "$m/.zfs/snapshot" "$m/.zfs" 2>/dev/null; exit 0; fi
    exists "$n" || exit 1
    if [[ -n "$(awk -F'\t' -v n="$n" 'index($1, n"/")==1' "$db")" && $r == 0 ]]; then exit 1; fi
    rm -rf "$(mnt_of "$n")"
    awk -F'\t' -v n="$n" '!($1==n || index($1, n"/")==1)' "$db" > "$db.new"; mv "$db.new" "$db"; exit 0 ;;
esac
exit 1
EOF

# SSH fuer rsync -e: Optionen und Host verwerfen, Befehl lokal ausfuehren.
cat > "$FAKE/ssh" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 && "$1" == -* ]]; do case "$1" in -p|-o|-c|-i|-l) shift 2 ;; *) shift ;; esac; done
shift
if [[ -n "${FAIL_MATCH:-}" && "$*" == *"$FAIL_MATCH"* ]]; then exit 12; fi
if [[ -n "${SLOW_MATCH:-}" && "$*" == *"$SLOW_MATCH"* ]]; then sleep 31.5; fi
exec "$@"
EOF

# findmnt: laengster eingehaengter Einhaengepunkt, der den Pfad enthaelt
cat > "$FAKE/findmnt" <<'EOF'
#!/usr/bin/env bash
p="${*: -1}"; best=""; bm=""
while IFS=$'\t' read -r n m; do
  grep -qxF -- "$n" "$T/unmounted" 2>/dev/null && continue
  if [[ "$p" == "$m" || "$p" == "$m"/* ]] && (( ${#m} > ${#bm} )); then best="$n"; bm="$m"; fi
done < "$FZ_DB"
[[ -n "$best" ]] && echo "$best"
EOF
REAL_RSYNC="$(command -v rsync)"; export REAL_RSYNC
mkdir -p "$FAKE/bin"
cat > "$FAKE/bin/rsync" <<'EOF'
#!/usr/bin/env bash
if [[ " $* " != *" --server "* && " $* " != *" --list-only "* ]]; then
  echo "xfer bpc=$(cat "$T/bpc.state" 2>/dev/null) pbs=$(cat "$T/pbs.state" 2>/dev/null) pbsapi=$(cat "$T/pbs.proxmox-backup.service" 2>/dev/null || cat "$T/pbs.state" 2>/dev/null)" >> "$T/events"
fi
exec "$REAL_RSYNC" "$@"
EOF
cat > "$FAKE/pgrep" <<'EOF'
#!/usr/bin/env bash
a=0; [[ "$1" == -af ]] && { a=1; shift; }; [[ "$1" == -f ]] && shift
pat="$1"; out="$(grep -E -- "$pat" "$T/procs" 2>/dev/null)"
[[ -n "$out" ]] || exit 1
if ((a)); then echo "$out"; else cut -d' ' -f1 <<<"$out"; fi
EOF

cat > "$FAKE/docker" <<'EOF'
#!/usr/bin/env bash
st="$(cat "$T/bpc.state")"
case "$1" in
  inspect) [[ "$st" == absent ]] && { echo "Error: No such object: x" >&2; exit 1; }
           [[ "$st" == running ]] && echo true || echo false ;;
  stop) [[ -n "${BPC_STOP_FAIL:-}" ]] && exit 1
        echo stopped > "$T/bpc.state"; echo "bpc-stop" >> "$T/events"; sed -i '/bin\/BackupPC/d' "$T/procs" ;;
  start) echo running > "$T/bpc.state"; echo "bpc-start" >> "$T/events"
         echo "100 /usr/bin/perl /usr/local/BackupPC/bin/BackupPC" >> "$T/procs" ;;
  exec) [[ "$st" == running && -z "${BPC_SMOKE_FAIL:-}" ]] && echo 'Got reply: %Info = ("pid" => 14)' || echo "no reply" ;;
esac
EOF

cat > "$FAKE/pct" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  status) s="$(cat "$T/ct/$2" 2>/dev/null)" || { echo "does not exist" >&2; exit 2; }; echo "status: $s" ;;
  exec)
    shift 3
    case "$1" in
      docker) shift; exec "$(dirname "$0")/docker" "$@" ;;
      systemctl)
        # Zustand je Dienst in $T/pbs.<unit>, sonst $T/pbs.state
        act="$2"; shift 2; q=0; [[ "${1:-}" == --quiet ]] && { q=1; shift; }
        case "$act" in
          is-active) st="$(cat "$T/pbs.$1" 2>/dev/null || cat "$T/pbs.state")"
                     if [[ "$st" == running ]]; then ((q)) || echo active; exit 0; else ((q)) || echo inactive; exit 3; fi ;;
          stop) for u in "$@"; do echo stopped > "$T/pbs.$u"; done; echo stopped > "$T/pbs.state"; echo "pbs-stop" >> "$T/events" ;;
          start) for u in "$@"; do echo running > "$T/pbs.$u"; done; echo running > "$T/pbs.state"; echo "pbs-start" >> "$T/events" ;;
        esac ;;
      proxmox-backup-manager) echo '[{"name":"NAS","path":"/PBS/NAS"}]' ;;
      proxmox-backup-debug)
        case "$2 $3" in
          "api get") case "$4" in
              */namespace) echo '[{"ns":""},{"ns":"GVMHP"}]' ;;
              */snapshots) if [[ "${5:-}" == --ns ]]; then echo '[{"backup-type":"ct","backup-id":"108","backup-time":1,"size":500},{"backup-type":"vm","backup-id":"100","backup-time":2,"size":9000}]'; else echo '[]'; fi ;;
              /nodes/localhost/tasks/*) if [[ -n "${PBS_VERIFY_FAIL:-}" ]]; then echo '{"status":"stopped","exitstatus":"verification failed"}'; else echo '{"status":"stopped","exitstatus":"OK"}'; fi ;;
            esac ;;
          "api create") echo "verify $*" >> "$T/events"; echo '"UPID:pbs:verify_snapshot:x:"' ;;
        esac ;;
    esac ;;
esac
EOF
chmod +x "$FAKE"/* "$FAKE"/bin/*

# --- Umgebung -------------------------------------------------------------
BOX="$T/box"
reset_world() {
  rm -rf "${T:?}/mnt" "${T:?}/state" "${T:?}/run" "$BOX" "${T:?}/events" "${T:?}/procs" "${T:?}/before" "${T:?}"/pbs.*; mkdir -p "$T/mnt/ZPool" "$T/state" "$T/run"
  printf 'ZPool\t%s\n' "$T/mnt/ZPool" > "$FZ_DB"
  "$FAKE/zfs" create ZPool/BackupPC; "$FAKE/zfs" create ZPool/Docker
  echo running > "$T/bpc.state"; echo running > "$T/pbs.state"; echo running > "$T/ct/901"
  echo "100 /usr/bin/perl /usr/local/BackupPC/bin/BackupPC" > "$T/procs"
  printf 'hostname: pbs\nlxc.mount.entry: %s PBS none defaults,bind,create=file\n[vorher]\nlxc.mount.entry: /alt PBS none bind\n' \
    "$T/mnt/ZPool/PBS" > "$T/pve/lxc/901.conf"
  : > "$T/events"; rm -f "$T/unmounted"
  # Offsite-Kopie (Snapshot Snap1) und aktueller Stand
  local b="$BOX/.zfs/snapshot/Snap1/ZPool"
  mkdir -p "$b/BackupPC/cpool/00/aa" "$b/BackupPC/cpool/01" "$b/BackupPC/pc/host1/5" "$b/Docker/backuppc/config" "$b/PBS/NAS/.chunks/0000"
  echo pool0 > "$b/BackupPC/cpool/00/aa/f0"; echo pool1 > "$b/BackupPC/cpool/01/f1"; echo bk > "$b/BackupPC/pc/host1/5/attrib"
  echo top > "$b/BackupPC/toplevel"; echo cfg > "$b/Docker/backuppc/config/config.pl"; echo sshcfg > "$b/Docker/backuppc/ssh_config"
  echo chunk > "$b/PBS/NAS/.chunks/0000/c1"
  mkdir -p "$BOX/ZPool"; cp -a "$b/." "$BOX/ZPool/"; echo live > "$BOX/ZPool/BackupPC/cpool/01/f1"
  # Bestand am Originalort: abweichend + ueberzaehlig
  local o="$T/mnt/ZPool"
  mkdir -p "$o/BackupPC/cpool/00/aa" "$o/BackupPC/cpool/01" "$o/BackupPC/pc/host1/6" "$o/BackupPC/pc/newhost/1" "$o/BackupPC/extra1/x/y" "$o/Docker/backuppc/config"
  echo changed > "$o/BackupPC/cpool/00/aa/f0"; echo newer > "$o/BackupPC/pc/host1/6/attrib"; echo n > "$o/BackupPC/pc/newhost/1/a"
  echo deep > "$o/BackupPC/extra1/x/y/z"; echo cfgold > "$o/Docker/backuppc/config/config.pl"; echo old > "$o/Docker/backuppc/config/stale"
  mkdir -p "$o/PBS/NAS/.chunks/0000"; echo oldchunk > "$o/PBS/NAS/.chunks/0000/c0"
  cp -a "$o" "$T/before"
}

plan() {   # id action-unabhaengiger Plan; $2 = Snapshot
  local id="$1" snap="$2" m="$T/mnt/ZPool" sr="$T/mnt/ZPool/OffsiteRestore/$1"
  jq -n --arg id "$id" --arg snap "$snap" --arg m "$m" --arg sr "$sr" '{id:$id, snapshot:$snap, items:[
    {dest:"ZPool/BackupPC", parallel:true, service:"backuppc", target:($m+"/BackupPC"), side:($sr+"/ZPool/BackupPC"),
     side_dataset:("ZPool/OffsiteRestore/"+$id), snap_dataset:"ZPool/BackupPC", snap_rel:"", create_dataset:"", est_bytes:1000},
    {dest:"ZPool/Docker/backuppc/config", parallel:false, service:"backuppc", target:($m+"/Docker/backuppc/config"),
     side:($sr+"/ZPool/Docker/backuppc/config"), side_dataset:("ZPool/OffsiteRestore/"+$id), snap_dataset:"ZPool/Docker",
     snap_rel:"backuppc/config", create_dataset:"", est_bytes:0},
    {dest:"ZPool/Docker/backuppc/ssh_config", parallel:false, service:"backuppc", target:($m+"/Docker/backuppc/ssh_config"),
     side:($sr+"/ZPool/Docker/backuppc/ssh_config"), side_dataset:("ZPool/OffsiteRestore/"+$id), snap_dataset:"ZPool/Docker",
     snap_rel:"backuppc/ssh_config", create_dataset:"", est_bytes:0},
    {dest:"ZPool/PBS/NAS", parallel:false, service:"pbs", target:($m+"/PBS/NAS"), side:($sr+"/ZPool/PBS/NAS"),
     side_dataset:("ZPool/OffsiteRestore/"+$id), snap_dataset:"ZPool", snap_rel:"PBS/NAS", create_dataset:"", est_bytes:0}
  ]}'
}

run() {   # id action [plan-json] -> rc
  local id="$1" action="$2"
  rm -f "$T/run/plan.json"; [[ -n "${3:-}" ]] && printf '%s' "$3" > "$T/run/plan.json"
  ${RUN_PREFIX:-} env PATH="$FAKE/bin:$PATH" OFFSITE_JOB_LOCK="$T/job.lock" RESTORE_LOCK_WAIT="${RESTORE_LOCK_WAIT:-2}" RUNDIR="$T/run" RESTORE_STATE_ROOT="$T/state" RESTORE_ID="$id" RESTORE_ACTION="$action" \
    OFFSITE_USER=u OFFSITE_HOST=box OFFSITE_PATH="$BOX" RESTORE_SSH="$FAKE/ssh" RSYNC_PARALLEL_JOBS=2 \
    RSYNC_LOW_PRIORITY=false BPC_VMID=0 BPC_CONTAINER=backuppc-backuppc PBS_VMID=901 PBS_STORE=NAS \
    ZFS_BIN="$FAKE/zfs" FINDMNT_BIN="$FAKE/findmnt" PCT_BIN="$FAKE/pct" DOCKER_BIN="$FAKE/docker" PGREP_BIN="$FAKE/pgrep" PVE_LXC_DIR="$T/pve/lxc" \
    RESTORE_SVC_WAIT=2 RESTORE_SVC_POLL=1 RESTORE_RSYNC_RETRIES=0 RESTORE_RETRY_SLEEP=0 RESTORE_HEARTBEAT=30 \
    bash "$ENGINE" > "$T/out.log" 2>&1
  local rc=$?
  return $rc
}
rc_of() { run "$@"; echo $?; }
same() {
  local d; d="$(diff -r --exclude=.zfs --exclude=OffsiteRestore "$1" "$2" 2>&1)" && return 0
  printf '%s\n' "$d" | head -n 4 | sed 's/^/      ! /' >&2; return 1
}
blocked() { [[ -f "$T/state/backup-blocked" ]]; }
showlog() { sed 's/^/      | /' "$T/out.log" | tail -n "${1:-15}"; }

ID1=20261221-100000; ID2=20261221-110000; S="$T/mnt/ZPool/OffsiteRestore/$ID1/ZPool"

# 1) Nebenablage aus Box-Snapshot: Bestand unberuehrt, keine Dienste, keine Sperre
reset_world
rc=$(rc_of "$ID1" box-side "$(plan "$ID1" Snap1)")
check "box-side rc=0" [ "$rc" = 0 ] || showlog
check "Nebenablage = Box-Snapshot (BackupPC, parallel)" same "$BOX/.zfs/snapshot/Snap1/ZPool/BackupPC" "$S/BackupPC"
check "Nebenablage Verzeichnis + Datei" same "$BOX/.zfs/snapshot/Snap1/ZPool/Docker" "$S/Docker"
check "Originalort unveraendert" same "$T/before" "$T/mnt/ZPool"
check "keine Dienste angefasst, keine Sperre" bash -c '! grep -qE "stop|start" "$T/events" && [ ! -f "$T/state/backup-blocked" ]'
check "Nebenablage als vollstaendig markiert" [ -f "$T/state/$ID1/side-complete" ]

# 2) Umschalten: Nebenablage -> Originalort
: > "$T/events"
rc=$(rc_of "$ID1" side-orig)
check "side-orig rc=0" [ "$rc" = 0 ] || showlog 30
check "Originalort = Box-Snapshot (Spiegel inkl. Loeschungen)" same "$BOX/.zfs/snapshot/Snap1/ZPool/BackupPC" "$T/mnt/ZPool/BackupPC"
check "ueberzaehlige Tiefe-1/2-Verzeichnisse entfernt" bash -c '[ ! -e "$T/mnt/ZPool/BackupPC/extra1" ] && [ ! -e "$T/mnt/ZPool/BackupPC/pc/newhost" ] && [ ! -e "$T/mnt/ZPool/BackupPC/pc/host1/6" ]'
check "Datei-Eintrag zurueckgeholt" grep -qx sshcfg "$T/mnt/ZPool/Docker/backuppc/ssh_config"
check "Sicherungs-Snapshots vor der ersten Uebertragung" bash -c 'awk "/^snapshot/{s=NR} /^xfer/{if(!x)x=NR} END{exit !(s && x && s<x)}" "$T/events"'
check "Sicherungs-Snapshot enthaelt alten Stand" same "$T/before/BackupPC" "$T/mnt/ZPool/BackupPC/.zfs/snapshot/pre_restore_$ID1"
check "keine Uebertragung bei laufendem Dienst" bash -c '! grep "^xfer" "$T/events" | grep -q running'
check "Dienste gestoppt und wieder gestartet" bash -c 'grep -q bpc-stop "$T/events" && grep -q bpc-start "$T/events" && grep -q pbs-stop "$T/events" && grep -q pbs-start "$T/events"'
check "PBS-Stichprobe: kleinste Sicherung geprueft" grep -q "backup-id 108" "$T/events"
check "Stichprobe liest wirklich (--ignore-verified false)" grep -q "backup-id 108.*--ignore-verified false" "$T/events"
check "keine Job-Meldungen (Beendet/Terminated) im Protokoll" bash -c '! grep -qE "^(Beendet|Terminated)" "$T/out.log"'
check "Sperre nach Erfolg aufgehoben" bash -c '[ ! -f "$T/state/backup-blocked" ]'

# 3) Zurueckrollen auf den Stand davor
rc=$(rc_of "$ID1" undo)
check "undo rc=0" [ "$rc" = 0 ] || showlog 30
# ssh_config gab es vorher nicht: kein Vorzustand, bleibt stehen (wird gemeldet).
check "Stand vor der Rueckholung wiederhergestellt" \
  bash -c 'diff -r --exclude=.zfs --exclude=OffsiteRestore --exclude=ssh_config "$T/before" "$T/mnt/ZPool" >/dev/null'
check "vorher fehlender Ort bleibt stehen und wird gemeldet" \
  bash -c 'grep -qx sshcfg "$T/mnt/ZPool/Docker/backuppc/ssh_config" && grep -q "Ort war vorher nicht vorhanden" "$T/out.log"'
check "Sperre nach Zurueckrollen aufgehoben" bash -c '[ ! -f "$T/state/backup-blocked" ]'

# 4) Aufraeumen
rc=$(rc_of "$ID1" cleanup)
check "cleanup rc=0" [ "$rc" = 0 ] || showlog
check "Nebenablage + leeres OffsiteRestore entfernt" bash -c '! grep -q OffsiteRestore "$FZ_DB"'
check "Sicherungs-Snapshots entfernt" bash -c '[ -z "$("$T/fake/zfs" list -H -t snapshot -o name)" ]'
check "Zustand der Rueckholung entfernt" [ ! -d "$T/state/$ID1" ]

# 5) Direkt vom aktuellen Stand an den Originalort, Abbruch mitten in der Uebertragung, Fortsetzen
reset_world
FAIL_MATCH="/ZPool/BackupPC/cpool/01/" rc=$(export FAIL_MATCH="/ZPool/BackupPC/cpool/01/"; rc_of "$ID2" box-orig "$(plan "$ID2" "")")
check "Teilfehler -> rc=3 (Daten unvollstaendig)" [ "$rc" = 3 ] || showlog 30
check "Sperre bleibt" blocked
check "BackupPC bleibt gestoppt" grep -qx stopped "$T/bpc.state"
check "Ergebnis vermerkt" bash -c 'jq -e ".rc==3 and .changed_target==true" "$T/state/'"$ID2"'/last.json" >/dev/null'
rc=$(rc_of "$ID2" box-orig)
check "Fortsetzen rc=0" [ "$rc" = 0 ] || showlog 30
check "Originalort = aktueller Box-Stand" same "$BOX/ZPool/BackupPC" "$T/mnt/ZPool/BackupPC"
check "Sicherungs-Snapshot nicht ersetzt (alter Stand)" same "$T/before/BackupPC" "$T/mnt/ZPool/BackupPC/.zfs/snapshot/pre_restore_$ID2"
check "Sperre aufgehoben, Dienste laufen" bash -c '[ ! -f "$T/state/backup-blocked" ] && grep -qx running "$T/bpc.state" && grep -qx running "$T/pbs.state"'

# 6) Verzeichnisliste nicht lesbar -> nichts geloescht
reset_world
rc=$(export FAIL_MATCH="$BOX/ZPool/BackupPC/"; rc_of "$ID2" box-orig "$(plan "$ID2" "")")
check "Listenfehler -> rc=3" [ "$rc" = 3 ] || showlog
check "nichts geloescht" bash -c '[ -e "$T/mnt/ZPool/BackupPC/extra1/x/y/z" ] && [ -e "$T/mnt/ZPool/BackupPC/pc/newhost/1/a" ]'

# 7) Dienst-Zustand unbekannt -> nichts veraendert, keine Sperre
reset_world
rm -f "$T/ct/901"
rc=$(rc_of "$ID2" box-orig "$(plan "$ID2" "")")
check "PBS-Zustand unbekannt -> rc=4" [ "$rc" = 4 ] || showlog
check "Originalort unveraendert, keine Sperre, BackupPC laeuft wieder" bash -c 'diff -r --exclude=.zfs --exclude=OffsiteRestore "$T/before" "$T/mnt/ZPool" >/dev/null && [ ! -f "$T/state/backup-blocked" ] && grep -qx running "$T/bpc.state"'

# 8) Funktionstest schlaegt fehl -> rc=4, Sperre bleibt
reset_world
rc=$(export PBS_VERIFY_FAIL=1; rc_of "$ID2" box-orig "$(plan "$ID2" "")")
check "PBS-Stichprobe fehlgeschlagen -> rc=4" [ "$rc" = 4 ] || showlog
check "Sperre bleibt bis zur Klaerung" blocked

# 9) andere Rueckholung gesperrt -> neue Aktion am Originalort verweigert
rc=$(rc_of 20261221-120000 box-orig "$(plan 20261221-120000 "")")
check "Sperre einer anderen Rueckholung -> rc=2" [ "$rc" = 2 ] || showlog
check "Aufraeumen einer gesperrten Rueckholung verweigert" [ "$(rc_of "$ID2" cleanup)" = 2 ]

# 10) Plan-Pruefung
reset_world
P="$(plan "$ID1" "")"
for bad_t in "/" "/ZPool" "$T/mnt/ZPool/../etc" "$T/mnt//ZPool/x" "relative/path"; do
  rc=$(rc_of "$ID1" box-orig "$(jq --arg t "$bad_t" '.items[0].target=$t' <<<"$P")")
  check "ungueltiges Ziel '$bad_t' -> rc=2" [ "$rc" = 2 ]
  rm -rf "${T:?}/state/$ID1"
done
rc=$(rc_of "$ID1" box-orig "$(jq '.items[0].dest="../etc"' <<<"$P")"); check "Quelle mit .. -> rc=2" [ "$rc" = 2 ]; rm -rf "${T:?}/state/$ID1"
rc=$(rc_of "$ID1" box-orig "$(jq '.items[1].target=.items[0].target+"/sub"' <<<"$P")"); check "ueberlappende Ziele -> rc=2" [ "$rc" = 2 ]; rm -rf "${T:?}/state/$ID1"
rc=$(rc_of "$ID1" box-side "$(jq '.items[0].side_dataset="ZPool/anders"' <<<"$P")"); check "fremdes Nebenablage-Dataset -> rc=2" [ "$rc" = 2 ]; rm -rf "${T:?}/state/$ID1"
rc=$(rc_of "$ID1" box-orig "$(jq '.snapshot="../x"' <<<"$P")"); check "ungueltiger Snapshot-Name -> rc=2" [ "$rc" = 2 ]; rm -rf "${T:?}/state/$ID1"
rc=$(rc_of "bad-id" box-orig "$P"); check "ungueltige ID -> rc=2" [ "$rc" = 2 ]
check "nach allen Pruefungen nichts veraendert" same "$T/before" "$T/mnt/ZPool"

# 11) weiteres Dataset unter dem Ziel -> verweigert
"$FAKE/zfs" create ZPool/BackupPC/child
rc=$(rc_of "$ID1" box-orig "$P")
check "Dataset unter dem Ziel -> rc=2" [ "$rc" = 2 ] || showlog
check "keine Sperre zurueckgeblieben" bash -c '[ ! -f "$T/state/backup-blocked" ]'
rm -rf "${T:?}/state/$ID1"

# 12) Umschalten ohne vollstaendige Nebenablage
reset_world
rc=$(export FAIL_MATCH="/cpool/00/"; rc_of "$ID1" box-side "$(plan "$ID1" Snap1)")
check "Nebenablage unvollstaendig -> rc=3" [ "$rc" = 3 ]
check "Umschalten von unvollstaendiger Nebenablage -> rc=2" [ "$(rc_of "$ID1" side-orig)" = 2 ]
check "Originalort unveraendert" same "$T/before" "$T/mnt/ZPool"

# 13) laufendes Offsite-Backup -> Rueckholung verweigert
echo "200 bash /dev/shm/offsite-backup/backup_nas.sh" >> "$T/procs"
check "Backup laeuft -> rc=5" [ "$(rc_of "$ID1" box-side)" = 5 ]

# 14) Neuanlage eines fehlenden Datasets (Totalverlust)
reset_world
"$FAKE/zfs" destroy -r ZPool/BackupPC
P2="$(plan "$ID2" Snap1 | jq '.items |= [.[0] | .snap_dataset="" | .create_dataset="ZPool/BackupPC" | .service=""]')"
rc=$(rc_of "$ID2" box-orig "$P2")
check "fehlendes Dataset angelegt und befuellt rc=0" [ "$rc" = 0 ] || showlog 30
check "Inhalt = Box-Snapshot" same "$BOX/.zfs/snapshot/Snap1/ZPool/BackupPC" "$T/mnt/ZPool/BackupPC"
rc=$(rc_of "$ID2" undo)
check "Zurueckrollen laesst neu angelegtes Dataset stehen (kein Vorzustand)" bash -c '[ '"$rc"' = 0 ] && [ -e "$T/mnt/ZPool/BackupPC/toplevel" ]'

# 15) Nicht-paralleles Ziel = Dataset-Wurzel: der Sicherungs-Snapshot (.zfs)
#     darf durch den Spiegel (--delete) nicht verschwinden
reset_world
"$FAKE/zfs" create ZPool/VMGuest
mkdir -p "$T/mnt/ZPool/VMGuest/dump" "$BOX/ZPool/VMGuest/dump"
echo alt > "$T/mnt/ZPool/VMGuest/dump/a.tar"; echo neu > "$BOX/ZPool/VMGuest/dump/b.tar"
P3="$(jq -n --arg m "$T/mnt/ZPool" --arg id "$ID1" '{id:$id, snapshot:"", items:[{dest:"ZPool/VMGuest", parallel:false,
  service:"", target:($m+"/VMGuest"), side:($m+"/OffsiteRestore/"+$id+"/ZPool/VMGuest"), side_dataset:("ZPool/OffsiteRestore/"+$id),
  snap_dataset:"ZPool/VMGuest", snap_rel:"", create_dataset:"", est_bytes:0}]}')"
rc=$(rc_of "$ID1" box-orig "$P3")
check "Dataset-Wurzel zurueckgeholt rc=0" [ "$rc" = 0 ] || showlog
check "Sicherungs-Snapshot ueberlebt den Spiegel" bash -c '"$T/fake/zfs" list -H -t snapshot -o name "ZPool/VMGuest@pre_restore_'"$ID1"'" >/dev/null'
check "Inhalt = Box" bash -c '[ -f "$T/mnt/ZPool/VMGuest/dump/b.tar" ] && [ ! -e "$T/mnt/ZPool/VMGuest/dump/a.tar" ]'
rc=$(rc_of "$ID1" undo)
check "Zurueckrollen der Dataset-Wurzel" bash -c '[ '"$rc"' = 0 ] && grep -qx alt "$T/mnt/ZPool/VMGuest/dump/a.tar" && [ ! -e "$T/mnt/ZPool/VMGuest/dump/b.tar" ]'

# 16) Abbruch (TERM) mitten in einer haengenden Uebertragung: alles endet sofort,
#     Ergebnis vermerkt, Dienste bleiben gestoppt, Sperre bleibt
reset_world
( export SLOW_MATCH="/ZPool/BackupPC/cpool/01/"; RUN_PREFIX=setsid run "$ID2" box-orig "$(plan "$ID2" "")" ) &
for _ in $(seq 1 100); do grep -q "Struktur" "$T/out.log" 2>/dev/null && pgrep -f "[s]leep 31[.]5" >/dev/null && break; sleep 0.2; done
epid="$(pgrep -f "bash $ENGINE" | head -n1)"
if [[ -n "$epid" ]]; then
  t0=$(date +%s); kill -TERM "$epid"
  for _ in $(seq 1 50); do kill -0 "$epid" 2>/dev/null || break; sleep 0.2; done
  check "Abbruch wirkt sofort (< 10 s)" [ $(( $(date +%s) - t0 )) -lt 10 ]
  check "keine haengenden Uebertragungen zurueck" bash -c '! pgrep -f "[s]leep 31[.]5" >/dev/null && ! pgrep -f "rsync .*$T/box" >/dev/null'
  check "Ergebnis: abgebrochen (130), Originalort veraendert vermerkt" \
    bash -c 'jq -e ".rc==130 and .changed_target==true" "$T/state/'"$ID2"'/last.json" >/dev/null'
  check "Sperre und gestoppte Dienste bleiben nach Abbruch" bash -c '[ -f "$T/state/backup-blocked" ] && grep -qx stopped "$T/bpc.state"'
else
  bad "Rueckholung fuer den Abbruch-Test nicht gefunden"; showlog
fi
pkill -f "[s]leep 31[.]5" 2>/dev/null; wait

# 17) Codex-Befund #22: Proxy aus, Backend an -> PBS gilt als laufend, wird gestoppt
reset_world
echo stopped > "$T/pbs.proxmox-backup-proxy.service"; echo running > "$T/pbs.proxmox-backup.service"
rc=$(rc_of "$ID2" box-orig "$(plan "$ID2" "")")
check "halb laufender PBS: rc=0" [ "$rc" = 0 ] || showlog 30
check "PBS-Backend vor der Uebertragung gestoppt" bash -c 'grep -q pbs-stop "$T/events" && ! grep "^xfer" "$T/events" | grep -q "pbsapi=running"'
check "PBS danach gestartet und geprueft" bash -c 'grep -q pbs-start "$T/events" && grep -q "backup-id 108" "$T/events"'

# 18) Codex-Befund #22: Umschalten scheitert an der Dienst-Pruefung, Zurueckrollen,
#     erneutes Umschalten muss wieder uebertragen (keine alten Fortschrittsmarken)
reset_world
rc=$(rc_of "$ID1" box-side "$(plan "$ID1" Snap1)")
rc=$(export PBS_VERIFY_FAIL=1; rc_of "$ID1" side-orig)
check "Umschalten mit fehlgeschlagener Pruefung -> rc=4" [ "$rc" = 4 ] || showlog
rc=$(rc_of "$ID1" undo)
check "Zurueckrollen danach rc=0" [ "$rc" = 0 ] || showlog
check "alter Stand wieder da" bash -c 'grep -qx changed "$T/mnt/ZPool/BackupPC/cpool/00/aa/f0"'
rc=$(rc_of "$ID1" side-orig)
check "erneutes Umschalten rc=0" [ "$rc" = 0 ] || showlog 30
check "erneutes Umschalten hat wirklich uebertragen" same "$BOX/.zfs/snapshot/Snap1/ZPool/BackupPC" "$T/mnt/ZPool/BackupPC"

# 19) Codex-Befund #22: Plan ohne Dienst, Ziel liegt aber in der Einbindung des
#     PBS-Containers -> PBS wird zur Laufzeit erkannt und gestoppt
reset_world
P4="$(plan "$ID2" "" | jq '.items |= [.[3] | .service = ""]')"
rc=$(rc_of "$ID2" box-orig "$P4")
check "PBS-Ziel ohne Dienst im Plan: rc=0" [ "$rc" = 0 ] || showlog 30
check "PBS zur Laufzeit erkannt, vor der Uebertragung gestoppt" bash -c 'grep -q "PBS wird mit gestoppt" "$T/out.log" && grep -q pbs-stop "$T/events" && ! grep "^xfer" "$T/events" | grep -q "pbs=running"'
check "alte Einbindung aus einem Snapshot-Abschnitt zaehlt nicht" bash -c '! grep -q "Einbindung /alt" "$T/out.log"'

# 20) Codex-Befund #22: Dataset vorhanden, aber nicht eingehaengt -> nichts schreiben
reset_world
echo ZPool/BackupPC > "$T/unmounted"
rc=$(rc_of "$ID2" box-orig "$(plan "$ID2" "")")
check "nicht eingehaengtes Ziel-Dataset -> rc=2" [ "$rc" = 2 ] || showlog
check "nichts geschrieben, keine Sperre, keine Snapshots" bash -c 'same() { diff -r --exclude=.zfs --exclude=OffsiteRestore "$1" "$2" >/dev/null; }; same "$T/before" "$T/mnt/ZPool" && [ ! -f "$T/state/backup-blocked" ] && ! grep -q "^snapshot" "$T/events"'

# 21) Umschalten bei nicht eingehaengter Nebenablage -> nichts aendern
reset_world
rc=$(rc_of "$ID1" box-side "$(plan "$ID1" Snap1)")
echo "ZPool/OffsiteRestore/$ID1" > "$T/unmounted"
rc=$(rc_of "$ID1" side-orig)
check "Nebenablage nicht eingehaengt -> Umschalten rc=2" [ "$rc" = 2 ] || showlog
check "Originalort unveraendert, keine Sperre" bash -c 'diff -r --exclude=.zfs --exclude=OffsiteRestore "$T/before" "$T/mnt/ZPool" >/dev/null && [ ! -f "$T/state/backup-blocked" ]'

# 22) Codex-Befund #22: Ziele a/b und a_b – eigene Fortschrittsmarken
reset_world
mkdir -p "$BOX/.zfs/snapshot/Snap1/K/a/b" "$BOX/.zfs/snapshot/Snap1/K/a_b"
echo eins > "$BOX/.zfs/snapshot/Snap1/K/a/b/f"; echo zwei > "$BOX/.zfs/snapshot/Snap1/K/a_b/f"
P5="$(jq -n --arg m "$T/mnt/ZPool" --arg id "$ID1" '{id:$id, snapshot:"Snap1", items:[
  {dest:"K/a/b", parallel:false, service:"", target:($m+"/Docker/k1"), side:($m+"/OffsiteRestore/"+$id+"/K/a/b"),
   side_dataset:("ZPool/OffsiteRestore/"+$id), snap_dataset:"ZPool/Docker", snap_rel:"k1", create_dataset:"", est_bytes:0},
  {dest:"K/a_b", parallel:false, service:"", target:($m+"/Docker/k2"), side:($m+"/OffsiteRestore/"+$id+"/K/a_b"),
   side_dataset:("ZPool/OffsiteRestore/"+$id), snap_dataset:"ZPool/Docker", snap_rel:"k2", create_dataset:"", est_bytes:0}]}')"
rc=$(rc_of "$ID1" box-side "$P5")
check "a/b und a_b: beide zurueckgeholt" bash -c '[ '"$rc"' = 0 ] && grep -qx eins "$T/mnt/ZPool/OffsiteRestore/'"$ID1"'/K/a/b/f" && grep -qx zwei "$T/mnt/ZPool/OffsiteRestore/'"$ID1"'/K/a_b/f"'

# 23) Codex-Befund #22: BackupPC-Quelle in einer PBS-Einbindung -> beide stoppen
reset_world
P6="$(plan "$ID2" "" | jq '.items |= [.[3] | .service = "backuppc"]')"
rc=$(rc_of "$ID2" box-orig "$P6")
check "BackupPC + PBS am selben Ziel: rc=0" [ "$rc" = 0 ] || showlog 30
check "beide Dienste vor der Uebertragung gestoppt" bash -c 'grep -q bpc-stop "$T/events" && grep -q pbs-stop "$T/events" && ! grep "^xfer" "$T/events" | grep -qE "bpc=running|pbs=running"'

# 24) Codex-Befund #22: symbolische Verknuepfung im Zielpfad -> nichts schreiben
reset_world
mkdir -p "$T/mnt/ZPool/Docker/echt"; ln -s "$T/mnt/ZPool/Docker/echt" "$T/mnt/ZPool/Docker/link"
P7="$(plan "$ID2" "" | jq --arg t "$T/mnt/ZPool/Docker/link/config" '.items |= [.[1] | .target = $t | .snap_rel = "link/config" | .service = ""]')"
rc=$(rc_of "$ID2" box-orig "$P7")
check "Zielpfad mit Verknuepfung -> rc=2" [ "$rc" = 2 ] || showlog
check "nichts geschrieben, keine Sperre" bash -c '[ -z "$(ls -A "$T/mnt/ZPool/Docker/echt")" ] && [ ! -f "$T/state/backup-blocked" ]'

# 25) Codex-Befund #22: Art von Quelle und Ziel passt nicht -> nichts schreiben
reset_world
mkdir -p "$T/mnt/ZPool/Docker/backuppc/ssh_config"; echo alt > "$T/mnt/ZPool/Docker/backuppc/ssh_config/x"
rc=$(rc_of "$ID2" box-orig "$(plan "$ID2" "" | jq '.items |= [.[2]]')")
check "Datei-Quelle, Ziel ist Verzeichnis -> rc=2" [ "$rc" = 2 ] || showlog
check "Verzeichnis unveraendert, keine Sperre" bash -c '[ "$(ls -A "$T/mnt/ZPool/Docker/backuppc/ssh_config")" = x ] && [ ! -f "$T/state/backup-blocked" ]'
rm -rf "${T:?}/state/$ID2"
rm -rf "$T/mnt/ZPool/Docker/backuppc/config"; echo datei > "$T/mnt/ZPool/Docker/backuppc/config"
rc=$(rc_of "$ID2" box-orig "$(plan "$ID2" "" | jq '.items |= [.[1]]')")
check "Verzeichnis-Quelle, Ziel ist Datei -> rc=2" [ "$rc" = 2 ] || showlog
check "Datei unveraendert" grep -qx datei "$T/mnt/ZPool/Docker/backuppc/config"

# 26) Codex-Befund #22: Sicherungs-Snapshot fehlt -> Zurueckrollen verweigert, Sperre bleibt
reset_world
rc=$(export FAIL_MATCH="/ZPool/BackupPC/cpool/01/"; rc_of "$ID2" box-orig "$(plan "$ID2" "")")
"$FAKE/zfs" destroy "ZPool/BackupPC@pre_restore_$ID2"
rc=$(rc_of "$ID2" undo)
check "Snapshot fehlt -> Zurueckrollen rc=2" [ "$rc" = 2 ] || showlog
check "Sperre bleibt" blocked

# 27) Codex-Befund #22: vermerkter Sicherungs-Snapshot fehlt -> Fortsetzen verweigert
reset_world
rc=$(export FAIL_MATCH="/ZPool/BackupPC/cpool/01/"; rc_of "$ID2" box-orig "$(plan "$ID2" "")")
"$FAKE/zfs" destroy "ZPool/BackupPC@pre_restore_$ID2"
rc=$(rc_of "$ID2" box-orig)
check "Snapshot weg -> Fortsetzen rc=2" [ "$rc" = 2 ] || showlog
check "kein Ersatz-Snapshot, Sperre bleibt" bash -c '! "$T/fake/zfs" list -H -t snapshot -o name "ZPool/BackupPC@pre_restore_'"$ID2"'" >/dev/null && [ -f "$T/state/backup-blocked" ]'

# 28) Codex-Befund #22: gemeinsame Sperre mit dem Backup – haelt ein Backup sie,
#     startet die Rueckholung nicht
reset_world
( flock 7; sleep 4 ) 7>"$T/job.lock" &
sleep 0.5
rc=$(rc_of "$ID2" box-orig "$(plan "$ID2" "")")
check "Sperre belegt -> rc=5, nichts veraendert" bash -c '[ '"$rc"' = 5 ] && diff -r --exclude=.zfs --exclude=OffsiteRestore "$T/before" "$T/mnt/ZPool" >/dev/null && [ ! -f "$T/state/backup-blocked" ]'
wait

# 29) Eigentuemer: die Box liefert alles mit ihrer uid; nach der Rueckholung
#     bekommen genau diese Dateien den Eigentuemer aus dem Plan (nur als root pruefbar)
if [[ "$(id -u)" == 0 ]]; then
  reset_world
  echo x > "$BOX/ZPool/Docker/backuppc/config/suid"; chmod 6755 "$BOX/ZPool/Docker/backuppc/config/suid"
  chown -R 4242:4242 "$BOX"                       # "Box-Benutzer"
  chmod 6755 "$BOX/ZPool/Docker/backuppc/config/suid"   # chown loescht Setuid/Setgid
  chown 0:0 "$T/mnt/ZPool/Docker/backuppc/config/stale"
  P8="$(plan "$ID2" "" | jq '.items |= [.[1] | .owner = "1000:1000" | .service = ""]')"
  rc=$(rc_of "$ID2" box-orig "$P8")
  check "Eigentuemer gesetzt rc=0" [ "$rc" = 0 ] || showlog
  check "zurueckgeholte Dateien gehoeren 1000:1000" bash -c '[ "$(find "$T/mnt/ZPool/Docker/backuppc/config" -printf "%U:%G\n" | sort -u)" = "1000:1000" ]'
  check "Setuid/Setgid bleiben erhalten (Codex-Befund #23)" bash -c '[ "$(stat -c %a "$T/mnt/ZPool/Docker/backuppc/config/suid")" = 6755 ]'
  reset_world
  chown -R 4242:4242 "$BOX"
  rc=$(rc_of "$ID1" box-side "$(plan "$ID1" Snap1 | jq '.items |= [.[1] | .owner = ""]')")
  check "ohne Eigentuemer: Hinweis, Box-Eigentuemer bleibt" bash -c '[ '"$rc"' = 0 ] && grep -q "Eigentuemer unbekannt" "$T/out.log" && [ "$(stat -c %u "$T/mnt/ZPool/OffsiteRestore/'"$ID1"'/ZPool/Docker/backuppc/config/config.pl")" = 4242 ]'
  rc=$(rc_of 20261221-130000 box-orig "$(plan 20261221-130000 "" | jq '.items |= [.[1] | .owner = "1:2:3"]')")
  check "ungueltiger Eigentuemer -> rc=2" [ "$rc" = 2 ]
else
  echo "[SKIP] Eigentuemer-Tests brauchen root"
fi

# 30) Gruppierte Teile (1.20): sehr grosse Verzeichnisse werden nach dem ersten
#     Byte gruppiert (hier schon ab 2 Geschwistern: cpool/00 + cpool/01 -> cpool/0*).
#     Teilfehler, Fortsetzung und Spiegel muessen wie ungruppiert funktionieren.
reset_world
mkdir -p "$T/mnt/ZPool/BackupPC/cpool/00/old"; echo x > "$T/mnt/ZPool/BackupPC/cpool/00/old/f"
P9="$(plan "$ID2" "" | jq '.items |= [.[0]]')"
rc=$(export SHARD_GROUP_MIN=2 FAIL_MATCH="/ZPool/BackupPC/cpool/"; rc_of "$ID2" box-orig "$P9")
check "Gruppen: Fehler im Gruppen-Teil -> rc=3" [ "$rc" = 3 ] || showlog 20
check "Gruppen: gemeldet, Teil-Bezeichnung im Protokoll" bash -c 'grep -q "2 Teile mit 2 Streams (1 davon gruppiert)" "$T/out.log" && grep -q "cpool/0\*" "$T/out.log"'
check "Gruppen: nur der fertige Teil vermerkt" bash -c \
  'grep -rqx "pc/host1" "$T/state/'"$ID2"'/done-box-orig/" && ! grep -rqx "cpool//0" "$T/state/'"$ID2"'/done-box-orig/"'
rc=$(export SHARD_GROUP_MIN=2; rc_of "$ID2" box-orig "$P9")
check "Gruppen: Fortsetzung rc=0" [ "$rc" = 0 ] || showlog 20
check "Gruppen: Originalort = Box (auch Loeschung innerhalb der Gruppe)" same "$BOX/ZPool/BackupPC" "$T/mnt/ZPool/BackupPC"
check "Gruppen: Fortsetzung uebertraegt nur den offenen Teil" bash -c 'grep -q "Teil fertig: cpool/0\*" "$T/out.log" && ! grep -q "Teil fertig: pc/host1" "$T/out.log"'

# 31) PBS-Pruefumgebung arbeitet auf der Nebenablage: nicht neu befuellen,
#     nicht umschalten, nicht loeschen (auch bei unlesbarem Zustand)
reset_world
rc=$(rc_of "$ID1" box-side "$(plan "$ID1" Snap1)")
check "Pruefumgebung: Nebenablage angelegt" [ "$rc" = 0 ]
printf '{"id":"%s","phase":"laeuft"}' "$ID1" > "$T/state/pbs-env.json"
for a in cleanup side-orig box-side; do
  rc=$(rc_of "$ID1" "$a")
  check "Pruefumgebung: $a verweigert (rc=2), Nebenablage bleibt" bash -c \
    '[ "$1" = 2 ] && grep -q "PBS-Pruefumgebung arbeitet auf der Nebenablage" "$2" && [ -d "$3/BackupPC" ]' _ "$rc" "$T/out.log" "$S"
done
echo 'kaputt{' > "$T/state/pbs-env.json"
rc=$(rc_of "$ID1" cleanup)
check "Pruefumgebung: unlesbarer Zustand sperrt ebenfalls" bash -c '[ "$1" = 2 ] && [ -d "$2/BackupPC" ]' _ "$rc" "$S"
printf '{"id":"20200101-000000","phase":"laeuft"}' > "$T/state/pbs-env.json"
rc=$(rc_of "$ID1" cleanup)
check "Pruefumgebung auf anderer Nebenablage: Aufraeumen erlaubt" bash -c '[ "$1" = 0 ] && [ ! -e "$2" ]' _ "$rc" "$T/mnt/ZPool/OffsiteRestore/$ID1"
rm -f "$T/state/pbs-env.json"

echo
if (( FAILS > 0 )); then echo "$FAILS Fehler"; exit 1; fi
echo "Alle Pruefungen bestanden"
