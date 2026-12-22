#!/usr/bin/env bash
# Rueckholung von der Offsite-Kopie. Laeuft auf dem ZFS-Host in der
# screen-Session "offsite-restore", gestartet vom Add-on (restore.py) ueber
# nas_bootstrap.sh: der Offsite-Key lebt wie beim Backup nur im ssh-agent (RAM).
#
# Aktionen (RESTORE_ACTION):
#   box-side   Storage Box -> Nebenablage <pool>/OffsiteRestore/<id>
#              (aendert nichts am Bestand, keine Dienste betroffen)
#   box-orig   Storage Box -> Originalort
#   side-orig  Nebenablage -> Originalort ("Umschalten")
#   undo       Snapshot @pre_restore_<id> -> Originalort ("Zurueckrollen")
#   cleanup    Nebenablage, @pre_restore_<id>-Snapshots und Zustand loeschen
#
# Regeln fuer alles, was den Originalort aendert (box-orig, side-orig, undo):
#  * Zuerst eine Backup-Sperre: solange die Rueckholung nicht vollstaendig ist,
#    darf kein Offsite-Lauf einen halben Stand zur Storage Box spiegeln.
#  * Betroffene Dienste (BackupPC, PBS) werden gestoppt und das geprueft.
#  * Vor der ersten Aenderung ein Snapshot jedes betroffenen Datasets
#    (@pre_restore_<id>). Ein vorhandener Snapshot wird nie ersetzt, auch nicht
#    bei einer Fortsetzung.
#  * Das Ziel wird ein exakter Spiegel der Quelle (--delete), der Snapshot macht
#    das umkehrbar.
#  * Dienste, die vorher liefen, werden danach gestartet und geprueft. Erst dann
#    faellt die Backup-Sperre.
# Bei einem Fehler waehrend der Uebertragung bleiben Dienste gestoppt und die
# Sperre bestehen: Fortsetzen oder Zurueckrollen.
set -euo pipefail

ts() { date '+%F %T'; }
say() { echo "$(ts): $*"; }

RUNDIR="${RUNDIR:-/dev/shm/offsite-restore}"
STATE_ROOT="${RESTORE_STATE_ROOT:-/var/lib/offsite-restore}"
BLOCK_FILE="$STATE_ROOT/backup-blocked"
ID="${RESTORE_ID:-}"
ACTION="${RESTORE_ACTION:-}"
OFFSITE_PATH="${OFFSITE_PATH:-/home}"
OFFSITE_PORT="${OFFSITE_PORT:-23}"
JOBS="${RSYNC_PARALLEL_JOBS:-4}"
[[ "$JOBS" =~ ^[1-9][0-9]*$ ]] || JOBS=4
BPC_VMID="${BPC_VMID:-0}"
BPC_CONTAINER="${BPC_CONTAINER:-}"
PBS_VMID="${PBS_VMID:-0}"
PBS_STORE="${PBS_STORE:-}"
[[ "$BPC_VMID" =~ ^[0-9]+$ ]] || BPC_VMID=0
[[ "$PBS_VMID" =~ ^[0-9]+$ ]] || PBS_VMID=0
# Austauschbar fuer die Tests (tests/restore_engine_test.sh).
ZFS="${ZFS_BIN:-zfs}"
PCT="${PCT_BIN:-pct}"
DOCKER="${DOCKER_BIN:-docker}"
PGREP="${PGREP_BIN:-pgrep}"
FINDMNT="${FINDMNT_BIN:-findmnt}"
PVE_LXC_DIR="${PVE_LXC_DIR:-/etc/pve/lxc}"
SVC_WAIT="${RESTORE_SVC_WAIT:-300}"
SVC_POLL="${RESTORE_SVC_POLL:-5}"
VERIFY_WAIT="${RESTORE_VERIFY_WAIT:-3600}"
RETRIES="${RESTORE_RSYNC_RETRIES:-5}"
RETRY_SLEEP="${RESTORE_RETRY_SLEEP:-120}"
HEARTBEAT="${RESTORE_HEARTBEAT:-60}"
SNAP_PREFIX="pre_restore_"
SIDE_PARENT="OffsiteRestore"

EX_PRE=2    # Vorpruefung: nichts geaendert
EX_DATA=3   # Uebertragung unvollstaendig
EX_SVC=4    # Dienste/Funktionstest
EX_BUSY=5   # anderer Lauf aktiv

SSH_CMD="${RESTORE_SSH:-ssh -p $OFFSITE_PORT -T -o BatchMode=yes -o Compression=no -c aes128-gcm@openssh.com -o ConnectTimeout=30 -o ServerAliveInterval=60 -o ServerAliveCountMax=10}"
REMOTE="${OFFSITE_USER:-}@${OFFSITE_HOST:-}"

PRIO=()
if [[ "${RSYNC_LOW_PRIORITY:-true}" == "true" ]]; then
  command -v nice >/dev/null 2>&1 && PRIO+=(nice -n 19)
  command -v ionice >/dev/null 2>&1 && PRIO+=(ionice -c 3)
fi

RESULT_RC=""
RESULT_MSG=""
SDIR=""
BLOCK_NEW=0      # Sperre in diesem Lauf neu gesetzt
CHANGED=0        # Originalort in diesem Lauf veraendert

progress() {
  if printf '%s\n' "$*" > "$RUNDIR/progress.tmp" 2>/dev/null; then
    mv -f "$RUNDIR/progress.tmp" "$RUNDIR/progress" 2>/dev/null || true
  fi
}
# Alle Nachfahren dieses Skripts (Teil-Subshells, rsync, ssh) beenden.
desc_pids() { local c; for c in $(pgrep -P "$1" 2>/dev/null); do echo "$c"; desc_pids "$c"; done; }
# Wartet, bis sie wirklich weg sind: danach laeuft keine Uebertragung mehr
# (wichtig z. B. fuer ein sofortiges Zurueckrollen).
kill_jobs() {
  local pids p alive _
  pids="$(desc_pids $$)"
  [[ -n "$pids" ]] || return 0
  # shellcheck disable=SC2086
  kill -TERM $pids 2>/dev/null || true
  for _ in $(seq 1 40); do
    alive=""
    for p in $pids; do kill -0 "$p" 2>/dev/null && alive="$alive $p"; done
    [[ -n "$alive" ]] || return 0
    sleep 0.25
  done
  # shellcheck disable=SC2086
  kill -KILL $alive 2>/dev/null || true
}

die() { local rc="$1"; shift; say "FEHLER: $*"; RESULT_RC="$rc"; RESULT_MSG="$*"; exit "$rc"; }

finish() {
  local rc="$1" msg="$2"
  RESULT_RC="$rc"; RESULT_MSG="$msg"
  if [[ "$rc" == 0 ]]; then say "ERGEBNIS: $msg"; else say "ERGEBNIS (rc=$rc): $msg"; fi
  exit "$rc"
}

write_result() {
  local rc="${RESULT_RC:-$1}" msg="${RESULT_MSG:-Lauf unerwartet beendet}"
  [[ -n "$SDIR" && -d "$SDIR" ]] || return 0
  local now; now="$(date +%s)"
  jq -n --arg id "$ID" --arg action "$ACTION" --argjson rc "${rc:-1}" --arg msg "$msg" \
    --argjson ended "$now" --argjson changed "$CHANGED" \
    '{id:$id, action:$action, rc:$rc, msg:$msg, ended:$ended, changed_target:($changed==1)}' \
    > "$SDIR/last.json.tmp" 2>/dev/null && mv -f "$SDIR/last.json.tmp" "$SDIR/last.json"
  printf '%s\t%s\t%s\t%s\n' "$now" "$ACTION" "${rc:-1}" "$msg" >> "$SDIR/history.tsv" 2>/dev/null || true
  if [[ -f "$RUNDIR/run.log" ]]; then
    mkdir -p "$SDIR/logs"
    cp -f "$RUNDIR/run.log" "$SDIR/logs/$(date +%Y%m%d-%H%M%S)-$ACTION.log" 2>/dev/null || true
    # hoechstens 20 Protokolle je Rueckholung
    find "$SDIR/logs" -maxdepth 1 -type f -name '*.log' -printf '%T@ %p\n' | sort -rn | tail -n +21 \
      | cut -d' ' -f2- | while IFS= read -r f; do rm -f -- "$f"; done
  fi
}

on_exit() {
  local rc=$?
  trap - EXIT
  kill_jobs
  write_result "$rc"
  exit "$rc"
}

on_signal() {
  trap - HUP INT TERM
  RESULT_RC=130
  if [[ "$CHANGED" == 1 ]]; then
    RESULT_MSG="Abgebrochen. Der Originalort ist unvollstaendig, Dienste bleiben gestoppt, Backup-Sperre bleibt: fortsetzen oder zurueckrollen."
  else
    RESULT_MSG="Abgebrochen."
    # Nichts geaendert: eine in diesem Lauf neu gesetzte Sperre wieder aufheben.
    [[ "$BLOCK_NEW" == 1 ]] && rm -f "$BLOCK_FILE"
  fi
  say "Abbruch-Signal: $RESULT_MSG"
  kill_jobs
  exit 130
}
trap on_exit EXIT
trap on_signal HUP INT TERM

# --- Pruefungen ---------------------------------------------------------------
# Absoluter, normalisierter Pfad mit mindestens zwei Ebenen (nie "/" oder ein Pool-Root).
valid_abs() {
  local p="$1"
  [[ "$p" == /* && "$p" != */ && "$p" != *//* && "$p" != *\\* && "$p" != *$'\n'* ]] || return 1
  [[ "$p/" != */./* && "$p/" != */../* ]] || return 1
  [[ "${p#/}" == */* ]]
}
valid_rel() {
  local p="$1"
  [[ -n "$p" && "$p" != /* && "$p" != */ && "$p" != *//* && "$p" != *\\* && "$p" != *$'\n'* ]] || return 1
  [[ "/$p/" != */./* && "/$p/" != */../* ]]
}
valid_ds() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_.:-]*(/[A-Za-z0-9_.:-]+)*$ && "$1" != *"/."* ]]; }
# Pfad $2 liegt in oder unter $1
under() { [[ "$2" == "$1" || "$2" == "$1"/* ]]; }

ds_exists() { "$ZFS" list -H -o name "$1" >/dev/null 2>&1; }
ds_mnt() { "$ZFS" get -H -o value mountpoint "$1" 2>/dev/null; }
snap_exists() { "$ZFS" list -H -t snapshot -o name "$1" >/dev/null 2>&1; }

[[ "$ID" =~ ^[0-9]{8}-[0-9]{6}$ ]] || { die $EX_PRE "ungueltige Rueckhol-ID '$ID'"; }
case "$ACTION" in box-side|box-orig|side-orig|undo|cleanup) ;; *) die $EX_PRE "unbekannte Aktion '$ACTION'" ;; esac

mkdir -p "$STATE_ROOT"; chmod 700 "$STATE_ROOT"
# Gemeinsame Sperre mit dem Backup (backup_nas.sh) fuer die ganze Laufzeit.
exec 9>"${OFFSITE_JOB_LOCK:-/run/lock/offsite-job.lock}"
if ! flock -w "${RESTORE_LOCK_WAIT:-120}" 9; then die $EX_BUSY "ein Offsite-Backup oder eine andere Rueckholung laeuft"; fi
if "$PGREP" -f '/dev/shm/offsite-backup/backup_nas.sh' >/dev/null 2>&1; then
  die $EX_BUSY "ein Offsite-Backup laeuft – Rueckholung erst danach"
fi
# Arbeitet die PBS-Pruefumgebung (pbs_env_nas.sh) auf der Nebenablage dieser
# Rueckholung, darf die Nebenablage weder neu befuellt noch umgeschaltet noch
# geloescht werden. Ein unlesbarer Zustand sperrt ebenfalls.
ENV_STATE="$STATE_ROOT/pbs-env.json"
if [[ -e "$ENV_STATE" ]]; then
  env_id="$(jq -r '.id // ""' "$ENV_STATE" 2>/dev/null)" || env_id="?"
  if [[ "$env_id" == "$ID" || "$env_id" == "?" ]]; then
    case "$ACTION" in
      box-side|side-orig|cleanup)
        die $EX_PRE "die PBS-Pruefumgebung arbeitet auf der Nebenablage von $ID – zuerst die Pruefumgebung beenden" ;;
    esac
  fi
fi

SDIR="$STATE_ROOT/$ID"
PLAN="$SDIR/plan.json"
if [[ ! -f "$PLAN" ]]; then
  [[ "$ACTION" == box-side || "$ACTION" == box-orig ]] || { die $EX_PRE "Rueckholung $ID gibt es nicht"; }
  [[ -s "$RUNDIR/plan.json" ]] || { die $EX_PRE "Plan fehlt"; }
  jq -e --arg id "$ID" '.id == $id and (.items | type == "array" and length > 0)' "$RUNDIR/plan.json" >/dev/null \
    || { die $EX_PRE "Plan passt nicht zur ID $ID"; }
  mkdir -p "$SDIR"; chmod 700 "$SDIR"
  cp "$RUNDIR/plan.json" "$PLAN"
elif [[ -s "$RUNDIR/plan.json" ]] && ! cmp -s "$RUNDIR/plan.json" "$PLAN"; then
  say "Hinweis: gespeicherter Plan der Rueckholung $ID wird verwendet (unveraendert seit dem ersten Lauf)"
fi

SNAP="$(jq -r '.snapshot // ""' "$PLAN")"
if [[ -n "$SNAP" && ! "$SNAP" =~ ^[A-Za-z0-9_:-][A-Za-z0-9._:-]*$ ]]; then
  die $EX_PRE "ungueltiger Snapshot-Name im Plan"
fi
if [[ -n "$SNAP" ]]; then BOXBASE="$OFFSITE_PATH/.zfs/snapshot/$SNAP"; else BOXBASE="$OFFSITE_PATH"; fi
valid_abs "$BOXBASE/x" || { die $EX_PRE "ungueltiger Offsite-Pfad '$OFFSITE_PATH'"; }

# Plan-Eintraege einlesen und pruefen.
I_DEST=(); I_PAR=(); I_SVC=(); I_TGT=(); I_SIDE=(); I_SIDEDS=(); I_SNAPDS=(); I_SNAPREL=(); I_CREATE=(); I_EST=(); I_OWN=()
while IFS=$'\t' read -r dest par svc tgt side sideds snapds snaprel create est own; do
  [[ "$own" == "-" ]] && own=""
  [[ -z "$own" || "$own" =~ ^[0-9]+:[0-9]+$ ]] || { die $EX_PRE "ungueltiger Eigentuemer '$own' im Plan"; }
  [[ "$snapds" == "-" ]] && snapds=""
  [[ "$snaprel" == "-" ]] && snaprel=""
  [[ "$create" == "-" ]] && create=""
  [[ "$svc" == "-" ]] && svc=""
  valid_rel "$dest" || { die $EX_PRE "ungueltiges Ziel '$dest' im Plan"; }
  valid_abs "$tgt" || { die $EX_PRE "ungueltiger Originalort '$tgt' im Plan"; }
  valid_abs "$side" || { die $EX_PRE "ungueltige Nebenablage '$side' im Plan"; }
  if ! valid_ds "$sideds" || [[ "$sideds" != */"$SIDE_PARENT/$ID" ]]; then die $EX_PRE "ungueltiges Nebenablage-Dataset '$sideds'"; fi
  [[ -z "$snapds" ]] || valid_ds "$snapds" || { die $EX_PRE "ungueltiges Dataset '$snapds'"; }
  [[ -z "$snaprel" ]] || valid_rel "$snaprel" || { die $EX_PRE "ungueltiger Pfad '$snaprel'"; }
  [[ -z "$create" ]] || valid_ds "$create" || { die $EX_PRE "ungueltiges Dataset '$create'"; }
  [[ -z "$snapds" || -z "$create" ]] || { die $EX_PRE "'$dest': Snapshot-Dataset und Neuanlage zugleich"; }
  # Dienste als Komma-Liste (backuppc,pbs)
  for s in ${svc//,/ }; do case "$s" in backuppc|pbs) ;; *) die $EX_PRE "unbekannter Dienst '$s'" ;; esac; done
  svc="${svc//,/ }"
  [[ "$par" == true || "$par" == false ]] || { die $EX_PRE "parallel muss true/false sein"; }
  [[ "$est" =~ ^[0-9]+$ ]] || est=0
  I_DEST+=("$dest"); I_PAR+=("$par"); I_SVC+=("$svc"); I_TGT+=("$tgt"); I_SIDE+=("$side")
  I_SIDEDS+=("$sideds"); I_SNAPDS+=("$snapds"); I_SNAPREL+=("$snaprel"); I_CREATE+=("$create"); I_EST+=("$est"); I_OWN+=("$own")
done < <(jq -r '.items[] | [.dest, (.parallel|tostring), (if (.service//"")=="" then "-" else .service end),
                 .target, .side, .side_dataset,
                 (if (.snap_dataset//"")=="" then "-" else .snap_dataset end),
                 (if (.snap_rel//"")=="" then "-" else .snap_rel end),
                 (if (.create_dataset//"")=="" then "-" else .create_dataset end),
                 ((.est_bytes//0)|tostring),
                 (if (.owner//"")=="" then "-" else .owner end)] | @tsv' "$PLAN")
N="${#I_DEST[@]}"
(( N > 0 )) || { die $EX_PRE "Plan ohne Eintraege"; }
# Zwei Eintraege duerfen sich nicht ueberlappen (sonst loescht einer den anderen).
for ((a = 0; a < N; a++)); do for ((b = 0; b < N; b++)); do
  (( a == b )) && continue
  if under "${I_TGT[$a]}" "${I_TGT[$b]}"; then die $EX_PRE "Ziele ueberlappen: ${I_TGT[$a]} / ${I_TGT[$b]}"; fi
done; done

# --- Quellen -----------------------------------------------------------------
# Quelle des Eintrags i fuer die aktuelle Aktion (rsync-Schreibweise, ohne /).
src_of() {
  local i="$1"
  case "$ACTION" in
    box-side|box-orig) printf '%s:%s' "$REMOTE" "$BOXBASE/${I_DEST[$i]}" ;;
    side-orig) printf '%s' "${I_SIDE[$i]}" ;;
    undo)
      local m; m="$(ds_mnt "${I_SNAPDS[$i]}")"
      if [[ -n "${I_SNAPREL[$i]}" ]]; then printf '%s' "$m/.zfs/snapshot/${SNAP_PREFIX}$ID/${I_SNAPREL[$i]}"
      else printf '%s' "$m/.zfs/snapshot/${SNAP_PREFIX}$ID"; fi ;;
  esac
}
dst_of() { if [[ "$ACTION" == box-side ]]; then printf '%s' "${I_SIDE[$1]}"; else printf '%s' "${I_TGT[$1]}"; fi; }
is_remote() { [[ "$ACTION" == box-side || "$ACTION" == box-orig ]]; }

# Art der Quelle: d (Verzeichnis), f (Datei), leer (fehlt). Remote ueber rsync
# --list-only, das die Storage Box unterstuetzt.
src_kind() {
  local s="$1" out rc=0
  if is_remote; then
    out="$(rsync --list-only -d --timeout=300 -e "$SSH_CMD" "$s" 2>&1)" || rc=$?
    (( rc == 0 )) || { printf ''; return 0; }
    case "$(printf '%s\n' "$out" | head -n1 | cut -c1)" in
      d) printf d ;; -) printf f ;; *) printf '' ;;
    esac
  else
    if [[ -d "$s" && ! -L "$s" ]]; then printf d; elif [[ -f "$s" && ! -L "$s" ]]; then printf f; else printf ''; fi
  fi
}

# Verzeichnisse auf Tiefe 1 und 2 der Quelle (relativ, je Zeile einer) nach $2.
# Ein Lesefehler ist fatal: eine leere Liste wuerde im Ziel alles als
# ueberzaehlig erscheinen lassen.
src_dirs12() {
  local s="$1" out="$2" rc attempt=1
  if ! is_remote; then
    find "$s" -mindepth 1 -maxdepth 2 -type d -printf '%P\n' > "$out.raw" || { say "FEHLER: Verzeichnisliste von $s nicht lesbar"; return 1; }
    grep -vE '^\.zfs(/|$)' "$out.raw" > "$out" || true
    rm -f "$out.raw"
    return 0
  fi
  while :; do
    rc=0
    rsync -r --list-only --timeout=300 -e "$SSH_CMD" -f '+ /*/' -f '+ /*/*/' -f '- *' "$s/" > "$out.raw" || rc=$?
    (( rc == 0 )) && break
    if (( attempt <= RETRIES )); then
      say "Verzeichnisliste von $s rc=$rc – neuer Versuch $attempt/$RETRIES in ${RETRY_SLEEP}s"
      sleep "$RETRY_SLEEP"; attempt=$(( attempt + 1 )); continue
    fi
    rm -f "$out.raw"; say "FEHLER: Verzeichnisliste von $s nicht lesbar (rc=$rc)"; return 1
  done
  sed -nE 's#^d[^ ]* +[0-9,.]+ +[0-9/]+ +[0-9:]+ (.+)$#\1#p' "$out.raw" | { grep -vE '^\.$|^\.zfs(/|$)' || true; } > "$out"
  rm -f "$out.raw"
}

# >>> Shard-Gruppen (wortgleich in backup_nas.sh und restore_nas.sh, geprueft
# von tests/shard_group_test.sh)
# Teile = Verzeichnisse der Tiefe 2 ("a/b"). Hat ein Verzeichnis der Tiefe 1
# sehr viele Unterverzeichnisse (PBS: .chunks/0000 ... ffff = 65536), wird nach
# dem ersten Byte des Namens gruppiert: "a//c" steht fuer alle a/c*. Sonst
# kostet jeder winzige Teil eine eigene ssh-Verbindung und der Lauf wird
# langsamer statt schneller. "//" kommt in einem echten Pfad nicht vor, die
# Schluessel bleiben so eindeutig.
SHARD_GROUP_MIN="${SHARD_GROUP_MIN:-1024}"
[[ "$SHARD_GROUP_MIN" =~ ^[0-9]+$ ]] || SHARD_GROUP_MIN=1024
group_shards() {   # stdin: "a/b" je Zeile; stdout: Teile ("a/b" oder "a//c")
  LC_ALL=C awk -v min="$SHARD_GROUP_MIN" '
    { i = index($0, "/"); if (i < 2 || i == length($0)) next
      if (index(substr($0, i + 1), "/")) next
      n[substr($0, 1, i - 1)]++; L[++c] = $0 }
    END { for (k = 1; k <= c; k++) {
            i = index(L[k], "/"); p = substr(L[k], 1, i - 1)
            if (min > 0 && n[p] >= min) {
              g = p "//" substr(L[k], i + 1, 1)
              if (!(g in s)) { s[g] = 1; print g }
            } else print L[k] } }'
}
# rsync-Filter fuer einen Gruppen-Teil "a//c" (uebertragen wird a/ nach a/):
# nur Verzeichnisse, deren Name mit c beginnt, samt Inhalt. Dateien direkt in
# a/ und alle anderen Verzeichnisse bleiben unberuehrt, auch von --delete
# (die Dateien uebernimmt der Struktur-Pass).
shard_filters() {   # $1 = c (ein Byte); stdout: Optionen, je Zeile eine
  local c="$1"
  case "$c" in '*'|'?'|'['|"\\") c="\\$c" ;; esac
  printf '%s\n' -f "+ /$c*/" -f "+ /$c*/**" -f '- *'
}
# <<< Shard-Gruppen

# --- rsync -------------------------------------------------------------------
# "- /.zfs": das ZFS-Snapshot-Verzeichnis eines Dataset-Wurzelverzeichnisses
# weder senden noch im Ziel loeschen (bei snapdir=visible sonst Snapshots
# kopiert bzw. per rmdir zerstoert).
RS_OPTS=(-aHAX -W --numeric-ids --timeout=600 --info=none -f '- /.zfs')

run_rsync() {   # label src dst [zusaetzliche Optionen ...]
  local label="$1" src="$2" dst="$3"; shift 3
  local attempt=1 rc hb
  while :; do
    # Lebenszeichen fuer den Haenger-Waechter. Ohne die Sperr-Datei (fd 9): ein
    # nachlaufendes sleep darf die naechste Rueckholung nicht blockieren.
    ( exec 9>&- 2>/dev/null; while sleep "$HEARTBEAT"; do say "laeuft: $label"; done ) &
    hb=$!
    rc=0
    # Im Hintergrund + wait: ein Abbruch-Signal greift sofort (der Trap eines
    # Vordergrund-rsync wuerde bis zu dessen Ende aufgeschoben).
    ${PRIO[@]+"${PRIO[@]}"} rsync "${RS_OPTS[@]}" "$@" -e "$SSH_CMD" "$src" "$dst" &
    wait "$!" || rc=$?
    pkill -P "$hb" 2>/dev/null || true
    { kill "$hb"; wait "$hb"; } 2>/dev/null || true   # ohne "Beendet"-Meldung im Protokoll
    if (( rc == 0 )); then return 0; fi
    # 23/24 sind bei einer Rueckholung kein Erfolg: es fehlen Dateien.
    case "$rc" in
      10|11|12|30|35|255)
        if (( attempt <= RETRIES )); then
          say "rsync $label rc=$rc – neuer Versuch $attempt/$RETRIES in ${RETRY_SLEEP}s"
          sleep "$RETRY_SLEEP"; attempt=$(( attempt + 1 )); continue
        fi ;;
    esac
    say "FEHLER: rsync $label endgueltig rc=$rc"
    return "$rc"
  done
}

# Kollisionsfreier Schluessel je Eintrag (a/b und a_b duerfen nicht zusammenfallen,
# Codex-Befund zu #22).
# Die Storage Box speichert keine fremden Eigentuemer: alles kommt mit der
# uid/gid des Box-Benutzers zurueck (Befund 2026-12-21, Live-Test). Bei einer
# Uebertragung von der Box setzt rsync deshalb beim Empfang den Eigentuemer aus
# dem Plan (--chown). rsync setzt die Rechte danach, Setuid/Setgid bleiben so
# erhalten (ein nachgeschaltetes chown haette sie geloescht, Codex-Befund zu #23).
owner_opts() {   # Eintrag -> Optionen auf stdout (je Zeile eine)
  local i="$1"
  is_remote || return 0
  [[ -n "${I_OWN[$i]}" ]] && printf '%s\n' "--chown=${I_OWN[$i]}"
  return 0
}
owner_hint() {
  local i="$1"
  if is_remote && [[ -z "${I_OWN[$i]}" ]]; then
    say "Hinweis: ${I_DEST[$i]}: Eigentuemer unbekannt – Dateien gehoeren dem Storage-Box-Benutzer"
  fi
  return 0
}

key_of() { printf '%s' "$1" | sha256sum | cut -c1-32; }

# Fortsetzungsstand: bei Live-Quelle ohne Backup-Sperre (box-side vom aktuellen
# Stand) kann sich die Quelle zwischen zwei Laeufen aendern, dann kein Ueberspringen.
resume_ok() { [[ "$ACTION" != box-side || -n "$SNAP" ]]; }
RES_DIR() { printf '%s/done-%s' "$SDIR" "$ACTION"; }
done_mark() { resume_ok || return 0; mkdir -p "$(RES_DIR)"; printf '%s\n' "$2" >> "$(RES_DIR)/$1"; }
is_done() { resume_ok || return 1; [[ -f "$(RES_DIR)/$1" ]] && grep -qxF -- "$2" "$(RES_DIR)/$1"; }

# Eintrag i uebertragen: Verzeichnis (mit Spiegel-Loeschung) oder Datei.
transfer_item() {
  local i="$1" kind="$2" src dst key own=()
  src="$(src_of "$i")"; dst="$(dst_of "$i")"; key="$(key_of "${I_DEST[$i]}")"
  mapfile -t own < <(owner_opts "$i")
  owner_hint "$i"
  if is_done "$key" "__item__"; then say "[$((i+1))/$N] ${I_DEST[$i]}: bereits fertig (frueherer Lauf)"; return 0; fi
  progress "Uebertragung $((i+1))/$N: ${I_DEST[$i]}"
  if [[ "$kind" == f ]]; then
    mkdir -p "$(dirname "$dst")"
    run_rsync "${I_DEST[$i]}" "$src" "$dst" ${own[@]+"${own[@]}"} || return 1
    done_mark "$key" "__item__"; return 0
  fi
  mkdir -p "$dst"
  if [[ "${I_PAR[$i]}" != true ]]; then
    say "[$((i+1))/$N] ${I_DEST[$i]}: $src/ -> $dst/"
    run_rsync "${I_DEST[$i]}" "$src/" "$dst/" --delete ${own[@]+"${own[@]}"} || return 1
    done_mark "$key" "__item__"; return 0
  fi

  # Parallel: Teile wie beim Backup (Tiefe 2, sehr grosse Verzeichnisse
  # gruppiert, siehe group_shards).
  local dirs=() shards=() d lst="$RUNDIR/dirs.$$"
  src_dirs12 "$src" "$lst" || return 1
  mapfile -t dirs < "$lst"; rm -f "$lst"
  mapfile -t shards < <(for d in "${dirs[@]}"; do [[ "$d" == */* ]] && printf '%s\n' "$d"; done | LC_ALL=C sort | group_shards)
  # Im Ziel vorhandene, in der Quelle fehlende Verzeichnisse der Tiefe 1/2
  # entfernen. Der Struktur-Pass kann sie nicht loeschen, weil ihr Inhalt
  # ausgeschlossen ist (Teile uebernehmen ihn).
  local -A have=()
  for d in "${dirs[@]}"; do have["$d"]=1; done
  local extra
  while IFS= read -r extra; do
    [[ -n "$extra" ]] || continue
    valid_rel "$extra" || continue
    # .zfs nie anfassen: rmdir in .zfs/snapshot zerstoert Snapshots.
    [[ "$extra" == .zfs || "$extra" == .zfs/* ]] && continue
    if [[ -z "${have[$extra]:-}" ]]; then
      # Tiefe 2 unter einem ebenfalls fehlenden Tiefe-1-Verzeichnis erledigt dessen Loeschung.
      [[ "$extra" == */* && -z "${have[${extra%%/*}]:-}" ]] && continue
      say "  entferne (nicht in der Quelle): $extra"
      rm -rf --one-file-system -- "${dst:?}/$extra"
    fi
  done < <(find "$dst" -mindepth 1 -maxdepth 2 -type d -printf '%P\n')
  local groups=0 gmsg=""
  for d in ${shards[@]+"${shards[@]}"}; do [[ "$d" == *//* ]] && groups=$(( groups + 1 )); done
  if (( groups > 0 )); then gmsg=" ($groups davon gruppiert)"; fi
  say "[$((i+1))/$N] ${I_DEST[$i]}: Struktur-Pass, dann ${#shards[@]} Teile mit $JOBS Streams$gmsg"
  run_rsync "${I_DEST[$i]} (Struktur)" "$src/" "$dst/" --delete -f '- /*/*/**' ${own[@]+"${own[@]}"} || return 1
  local rc_dir; rc_dir="$(mktemp -d "$RUNDIR/shards.XXXXXX")"
  local total="${#shards[@]}" n=0 sh s_from s_to s_lbl g_a g_c flt=()
  for sh in ${shards[@]+"${shards[@]}"}; do
    n=$(( n + 1 ))
    if is_done "$key" "$sh"; then continue; fi
    s_from="$src/$sh/"; s_to="$dst/$sh/"; s_lbl="$sh"; flt=()
    if [[ "$sh" == *//* ]]; then
      g_a="${sh%%//*}"; g_c="${sh#*//}"
      if ! valid_rel "$g_a" || [[ -z "$g_c" || "$g_c" == */* ]]; then
        say "FEHLER: ungueltiger Teil: $sh"; rm -rf "$rc_dir"; return 1
      fi
      s_from="$src/$g_a/"; s_to="$dst/$g_a/"; s_lbl="$g_a/$g_c*"
      mapfile -t flt < <(shard_filters "$g_c")
    fi
    while (( $(jobs -rp | wc -l) >= JOBS + 0 )); do wait -n 2>/dev/null || true; done
    (
      if run_rsync "${I_DEST[$i]}/$s_lbl" "$s_from" "$s_to" --delete ${flt[@]+"${flt[@]}"} ${own[@]+"${own[@]}"}; then
        done_mark "$key" "$sh"
        say "  Teil fertig: $s_lbl"
      else
        : > "$rc_dir/fail.$BASHPID"
      fi
    ) &
    progress "Uebertragung $((i+1))/$N: ${I_DEST[$i]} – Teil $n/$total"
  done
  wait
  local fails; fails="$(find "$rc_dir" -type f -name 'fail.*' | wc -l)"
  rm -rf "$rc_dir"
  if (( fails > 0 )); then say "FEHLER: $fails von $total Teilen fehlgeschlagen"; return 1; fi
  done_mark "$key" "__item__"
}

# --- Dienste -----------------------------------------------------------------
# Zustand: running | stopped | absent | unknown
ct_state() {
  local v="$1" out
  [[ -d "$PVE_LXC_DIR" ]] || { printf unknown; return; }
  [[ -f "$PVE_LXC_DIR/$v.conf" ]] || { printf absent; return; }
  out="$("$PCT" status "$v" 2>/dev/null)" || { printf unknown; return; }
  case "$out" in *running*) printf running ;; *stopped*) printf stopped ;; *) printf unknown ;; esac
}
bpc() { if (( BPC_VMID > 0 )); then "$PCT" exec "$BPC_VMID" -- docker "$@"; else "$DOCKER" "$@"; fi; }
bpc_procs() { "$PGREP" -af 'bin/BackupPC( |_|$)' 2>/dev/null || true; }
bpc_state() {
  [[ -n "$BPC_CONTAINER" ]] || { printf unknown; return; }
  if (( BPC_VMID > 0 )); then
    local c; c="$(ct_state "$BPC_VMID")"
    [[ "$c" == running ]] || { printf '%s' "$c"; return; }
  fi
  local out rc=0
  out="$(bpc inspect -f '{{.State.Running}}' "$BPC_CONTAINER" 2>&1)" || rc=$?
  if (( rc != 0 )); then
    case "$out" in *"No such"*) printf absent ;; *) printf unknown ;; esac; return
  fi
  case "$out" in true) printf running ;; false) printf stopped ;; *) printf unknown ;; esac
}
pbs() { if (( PBS_VMID > 0 )); then "$PCT" exec "$PBS_VMID" -- "$@"; else "$@"; fi; }
# Beide Dienste zaehlen: "gestoppt" nur, wenn Proxy UND Backend aus sind
# (Codex-Befund zu #22: Proxy aus, Backend an galt sonst als gestoppt).
pbs_state() {
  if (( PBS_VMID > 0 )); then
    local c; c="$(ct_state "$PBS_VMID")"
    [[ "$c" == running ]] || { printf '%s' "$c"; return; }
  fi
  local a b
  a="$(pbs systemctl is-active proxmox-backup-proxy.service 2>/dev/null || true)"
  b="$(pbs systemctl is-active proxmox-backup.service 2>/dev/null || true)"
  local up='^(active|activating|reloading|deactivating)$' down='^(inactive|failed)$'
  if [[ "$a" =~ $down && "$b" =~ $down ]]; then printf stopped
  elif [[ "$a" =~ $up || "$b" =~ $up ]]; then printf running
  else printf unknown; fi
}

wait_until() {   # timeout_s befehl...
  local t="$1"; shift; local waited=0
  while (( waited <= t )); do
    "$@" && return 0
    sleep "$SVC_POLL"; waited=$(( waited + SVC_POLL ))
  done
  return 1
}
bpc_quiet() { [[ -z "$(bpc_procs)" ]]; }
bpc_up() { [[ "$(bpc_state)" == running && -n "$("$PGREP" -af 'bin/BackupPC( |$)' 2>/dev/null || true)" ]]; }
pbs_down() { [[ "$(pbs_state)" == stopped ]]; }
pbs_up() { pbs systemctl is-active --quiet proxmox-backup.service 2>/dev/null && pbs systemctl is-active --quiet proxmox-backup-proxy.service 2>/dev/null; }

svc_stop() {
  local s="$1" st f="$SDIR/svc-$1"
  if [[ "$s" == backuppc ]]; then st="$(bpc_state)"; else st="$(pbs_state)"; fi
  [[ "$st" != unknown ]] || { say "FEHLER: Zustand von $s nicht feststellbar – breche ab"; return 1; }
  # Vorzustand nur beim ersten Stopp merken (eine Fortsetzung findet "stopped" vor).
  [[ -f "$f" ]] || printf '%s\n' "$st" > "$f"
  case "$st" in
    absent) say "$s: nicht vorhanden – nichts zu stoppen"; return 0 ;;
    stopped) say "$s: laeuft nicht"; return 0 ;;
  esac
  say "$s: stoppe ..."
  if [[ "$s" == backuppc ]]; then
    bpc stop -t 180 "$BPC_CONTAINER" >/dev/null || { say "FEHLER: BackupPC-Container laesst sich nicht stoppen"; return 1; }
    wait_until "$SVC_WAIT" bpc_quiet || { say "FEHLER: BackupPC-Prozesse laufen weiter:"; bpc_procs | cut -c1-160; return 1; }
  else
    pbs systemctl stop proxmox-backup-proxy.service proxmox-backup.service || { say "FEHLER: PBS laesst sich nicht stoppen"; return 1; }
    wait_until "$SVC_WAIT" pbs_down || { say "FEHLER: PBS laeuft weiter"; return 1; }
  fi
  say "$s: gestoppt"
}

bpc_smoke() {
  local main bindir out
  main="$("$PGREP" -af 'bin/BackupPC( |$)' 2>/dev/null | head -n1 || true)"
  bindir="$(printf '%s\n' "$main" | tr ' ' '\n' | grep -E '/bin/BackupPC$' | head -n1 || true)"
  bindir="${bindir%/BackupPC}"
  [[ -n "$bindir" ]] || { say "FEHLER: BackupPC-Hauptprozess nicht gefunden"; return 1; }
  local tries=0
  while (( tries < 24 )); do
    out="$(bpc exec -u backuppc "$BPC_CONTAINER" "$bindir/BackupPC_serverMesg" status info 2>&1 || true)"
    if [[ "$out" == *"Got reply"* && "$out" == *"%Info"* ]]; then say "BackupPC: Server antwortet (status info)"; return 0; fi
    sleep "$SVC_POLL"; tries=$(( tries + 1 ))
  done
  say "FEHLER: BackupPC antwortet nicht: $(printf '%s' "$out" | head -c 200)"
  return 1
}

pbs_smoke() {
  local list ns_json ns all=() smallest upid st waited=0
  list="$(pbs proxmox-backup-manager datastore list --output-format json 2>/dev/null || true)"
  if ! jq -e --arg s "$PBS_STORE" 'map(.name) | index($s) != null' <<<"$list" >/dev/null 2>&1; then
    say "FEHLER: PBS kennt den Datastore '$PBS_STORE' nicht"; return 1
  fi
  ns_json="$(pbs proxmox-backup-debug api get "/admin/datastore/$PBS_STORE/namespace" --output-format json 2>/dev/null || true)"
  mapfile -t all < <(jq -r '.[].ns' <<<"$ns_json" 2>/dev/null || true)
  (( ${#all[@]} > 0 )) || all=("")
  local snaps="[]" one
  for ns in "${all[@]}"; do
    if [[ -n "$ns" ]]; then one="$(pbs proxmox-backup-debug api get "/admin/datastore/$PBS_STORE/snapshots" --ns "$ns" --output-format json 2>/dev/null || echo '[]')"
    else one="$(pbs proxmox-backup-debug api get "/admin/datastore/$PBS_STORE/snapshots" --output-format json 2>/dev/null || echo '[]')"; fi
    snaps="$(jq -c --arg ns "$ns" --argjson a "$snaps" '$a + [ .[] | . + {ns:$ns} ]' <<<"$one" 2>/dev/null || printf '%s' "$snaps")"
  done
  local count; count="$(jq 'length' <<<"$snaps")"
  if (( count == 0 )); then say "FEHLER: PBS sieht keine Sicherungen im Datastore '$PBS_STORE'"; return 1; fi
  say "PBS: Datastore '$PBS_STORE' mit $count Sicherungen in ${#all[@]} Namespace(s)"
  smallest="$(jq -c 'map(select((.size // 0) > 0)) | sort_by(.size) | .[0] // empty' <<<"$snaps")"
  [[ -n "$smallest" ]] || { say "PBS: keine Sicherung mit Groesse – Stichprobe entfaellt"; return 0; }
  local t i bt nsarg=()
  t="$(jq -r '."backup-type"' <<<"$smallest")"; i="$(jq -r '."backup-id"' <<<"$smallest")"
  bt="$(jq -r '."backup-time"' <<<"$smallest")"; ns="$(jq -r '.ns' <<<"$smallest")"
  [[ -n "$ns" ]] && nsarg=(--ns "$ns")
  say "PBS: Stichprobe – pruefe Sicherung ${ns:+$ns/}$t/$i ($(jq -r '.size' <<<"$smallest") Bytes)"
  # --ignore-verified false: auch eine kuerzlich gepruefte Sicherung wirklich lesen
  # (sonst meldet PBS nur "SKIPPED: recently verified", Live-Test 2026-12-21)
  upid="$(pbs proxmox-backup-debug api create "/admin/datastore/$PBS_STORE/verify" "${nsarg[@]}" \
          --backup-type "$t" --backup-id "$i" --backup-time "$bt" --ignore-verified false \
          --output-format json 2>/dev/null | jq -r '.' 2>/dev/null || true)"
  [[ "$upid" == UPID:* ]] || { say "FEHLER: Pruefung liess sich nicht starten"; return 1; }
  while (( waited <= VERIFY_WAIT )); do
    st="$(pbs proxmox-backup-debug api get "/nodes/localhost/tasks/$upid/status" --output-format json 2>/dev/null || true)"
    if [[ "$(jq -r '.status // ""' <<<"$st" 2>/dev/null)" == stopped ]]; then
      if [[ "$(jq -r '.exitstatus // ""' <<<"$st")" == OK ]]; then say "PBS: Stichprobe in Ordnung"; return 0; fi
      say "FEHLER: Stichprobe fehlgeschlagen: $(jq -r '.exitstatus // ""' <<<"$st")"; return 1
    fi
    (( waited % 300 == 0 )) && say "PBS: Stichprobe laeuft (${waited}s)"
    sleep 15; waited=$(( waited + 15 ))
  done
  say "FEHLER: Stichprobe nach ${VERIFY_WAIT}s nicht fertig (Aufgabe $upid laeuft weiter)"
  return 1
}

svc_start() {
  local s="$1" pre f="$SDIR/svc-$1"
  pre="$(cat "$f" 2>/dev/null || echo unknown)"
  if [[ "$pre" != running ]]; then
    say "$s: lief vorher nicht ($pre) – bleibt so, kein Funktionstest"
    return 0
  fi
  say "$s: starte ..."
  if [[ "$s" == backuppc ]]; then
    bpc start "$BPC_CONTAINER" >/dev/null || { say "FEHLER: BackupPC-Container startet nicht"; return 1; }
    wait_until "$SVC_WAIT" bpc_up || { say "FEHLER: BackupPC kommt nicht hoch"; return 1; }
    bpc_smoke || return 1
  else
    pbs systemctl start proxmox-backup.service proxmox-backup-proxy.service || { say "FEHLER: PBS startet nicht"; return 1; }
    wait_until "$SVC_WAIT" pbs_up || { say "FEHLER: PBS kommt nicht hoch"; return 1; }
    pbs_smoke || return 1
  fi
}

# Dienst-Zuordnung zur Laufzeit pruefen: ein Ziel, das der PBS-Container
# einbindet, gehoert zum PBS – auch wenn der Plan (z. B. bei fehlendem
# PBS-Container erstellt) nichts davon wusste (Codex-Befund zu #22).
pbs_binds() {
  local f="$PVE_LXC_DIR/$PBS_VMID.conf" line src
  [[ -f "$f" ]] || return 0
  while IFS= read -r line; do
    [[ "$line" == \[* ]] && break      # Snapshot-Abschnitte gehoeren nicht zur aktuellen Konfiguration
    case "$line" in
      lxc.mount.entry:*) src="$(awk '{print $2}' <<<"$line")" ;;
      mp[0-9]*:*) src="${line#*:}"; src="${src# }"; src="${src%%,*}" ;;
      *) continue ;;
    esac
    [[ "$src" == /* ]] && printf '%s\n' "${src%/}"
  done < "$f"
}
if (( PBS_VMID > 0 )) && [[ "$ACTION" =~ ^(box-orig|side-orig|undo)$ ]]; then
  [[ -d "$PVE_LXC_DIR" ]] || die $EX_PRE "PVE-Konfiguration ($PVE_LXC_DIR) nicht lesbar – Dienst-Zuordnung nicht pruefbar"
  while IFS= read -r b; do
    [[ -n "$b" ]] || continue
    for ((i = 0; i < N; i++)); do
      # PBS hinzufuegen, BackupPC behalten (Codex-Befund zu #22: ein Ziel kann zu beiden gehoeren)
      if [[ " ${I_SVC[$i]} " != *" pbs "* ]] && { under "$b" "${I_TGT[$i]}" || under "${I_TGT[$i]}" "$b"; }; then
        say "Hinweis: ${I_DEST[$i]} liegt in der Einbindung $b des PBS-Containers – PBS wird mit gestoppt"
        I_SVC[i]="${I_SVC[$i]:+${I_SVC[$i]} }pbs"
      fi
    done
  done < <(pbs_binds)
fi

SERVICES=()
for s in backuppc pbs; do
  for ((i = 0; i < N; i++)); do [[ " ${I_SVC[$i]} " == *" $s "* ]] && { SERVICES+=("$s"); break; }; done
done

# --- Aktionen ----------------------------------------------------------------
check_sources() {
  local i k
  KINDS=()
  for ((i = 0; i < N; i++)); do
    if [[ "$ACTION" == undo ]]; then
      # Neu angelegtes Dataset: kein Vorzustand, bleibt stehen.
      if [[ -z "${I_SNAPDS[$i]}" ]]; then KINDS+=("-"); continue; fi
      # Fehlt der Sicherungs-Snapshot, ist Zurueckrollen nicht moeglich – nicht
      # ueberspringen (Codex-Befund zu #22: sonst Erfolg + Sperre aufgehoben
      # trotz halb zurueckgeholter Daten).
      if ! snap_exists "${I_SNAPDS[$i]}@${SNAP_PREFIX}$ID"; then
        say "FEHLER: Sicherungs-Snapshot ${I_SNAPDS[$i]}@${SNAP_PREFIX}$ID fehlt – Zurueckrollen von ${I_DEST[$i]} nicht moeglich"
        return 1
      fi
    fi
    k="$(src_kind "$(src_of "$i")")"
    if [[ -z "$k" ]]; then
      if [[ "$ACTION" == undo ]]; then KINDS+=("-"); continue; fi
      say "FEHLER: Quelle fehlt: $(src_of "$i")"; return 1
    fi
    KINDS+=("$k")
  done
}

# Unter dem Ziel duerfen keine weiteren Datasets eingehaengt sein (sie laegen
# ausserhalb des Sicherungs-Snapshots und wuerden mit ueberschrieben).
check_children() {
  local i m
  while IFS=$'\t' read -r _ m; do
    for ((i = 0; i < N; i++)); do
      [[ "$m" == "${I_TGT[$i]}"/* ]] && { say "FEHLER: unter ${I_TGT[$i]} haengt ein weiteres Dataset ($m)"; return 1; }
    done
  done < <("$ZFS" list -H -t filesystem -o name,mountpoint 2>/dev/null)
  return 0
}

fs_of() { "$FINDMNT" -n -o SOURCE --target "$1" 2>/dev/null | head -n1; }
nearest_existing() {
  local p="$1"
  while [[ "$p" != / && ! -e "$p" ]]; do p="${p%/*}"; [[ -n "$p" ]] || p=/; done
  printf '%s' "$p"
}
ds_mounted() { [[ "$("$ZFS" get -H -o value mounted "$1" 2>/dev/null)" == yes ]]; }
# Das Ziel muss auf dem eingehaengten Dataset liegen, dessen Snapshot schuetzt –
# sonst schriebe rsync ins uebergeordnete Dateisystem (Codex-Befund zu #22).
target_on() {   # Ziel Dataset
  local t="$1" d="$2"
  ds_mounted "$d" || { say "FEHLER: Dataset $d ist nicht eingehaengt"; return 1; }
  [[ "$(fs_of "$(nearest_existing "$t")")" == "$d" ]] || { say "FEHLER: $t liegt nicht auf dem Dateisystem $d"; return 1; }
}
# Pfad ohne symbolische Verknuepfung (vorhandene Teile aufgeloest = Pfad selbst).
# Sonst zeigte z. B. beim Zurueckrollen die Verknuepfung im Snapshot auf den
# Live-Bestand (Codex-Befund zu #22).
no_symlink() {
  local r; r="$(realpath -m -- "$1" 2>/dev/null)" || r=""
  [[ "$r" == "$1" ]] || { say "FEHLER: $1 enthaelt eine symbolische Verknuepfung (${r:-?})"; return 1; }
}
check_mounts() {
  local i d want
  for ((i = 0; i < N; i++)); do
    no_symlink "${I_TGT[$i]}" || return 1
    [[ "$ACTION" == side-orig ]] && { no_symlink "${I_SIDE[$i]}" || return 1; }
    # Art von Quelle und Ziel muss passen (Codex-Befund zu #22: eine Datei in ein
    # vorhandenes Verzeichnis gleichen Namens wuerde darin abgelegt)
    case "${KINDS[$i]:-}" in
      f) if [[ -d "${I_TGT[$i]}" ]]; then say "FEHLER: ${I_TGT[$i]} ist ein Verzeichnis, die Quelle eine Datei"; return 1; fi ;;
      d) if [[ -e "${I_TGT[$i]}" && ! -d "${I_TGT[$i]}" ]]; then say "FEHLER: ${I_TGT[$i]} ist kein Verzeichnis, die Quelle schon"; return 1; fi ;;
    esac
    # Umschalten liest aus der Nebenablage: sie muss eingehaengt sein, sonst
    # wuerde ein leerer Einhaengepunkt als Quelle das Ziel leeren.
    if [[ "$ACTION" == side-orig ]]; then
      target_on "${I_SIDE[$i]}" "${I_SIDEDS[$i]}" || return 1
    fi
    d="${I_SNAPDS[$i]}"
    [[ -n "$d" ]] || continue          # Neuanlage: Pruefung nach dem Anlegen
    ds_exists "$d" || { say "FEHLER: Dataset $d fehlt"; return 1; }
    want="$(ds_mnt "$d")"; [[ -n "${I_SNAPREL[$i]}" ]] && want="$want/${I_SNAPREL[$i]}"
    [[ "$want" == "${I_TGT[$i]}" ]] || { say "FEHLER: ${I_TGT[$i]} passt nicht zum Dataset $d ($want)"; return 1; }
    target_on "${I_TGT[$i]}" "$d" || return 1
  done
}

set_block() {
  if [[ -f "$BLOCK_FILE" ]]; then
    local other; other="$(cut -d' ' -f1 "$BLOCK_FILE")"
    if [[ "$other" != "$ID" ]]; then say "FEHLER: Rueckholung $other ist unvollstaendig (Backup-Sperre) – erst abschliessen oder zurueckrollen"; return 1; fi
    return 0
  fi
  printf '%s %s %s\n' "$ID" "$ACTION" "$(date +%s)" > "$BLOCK_FILE"
  BLOCK_NEW=1
  say "Backup-Sperre gesetzt (kein Offsite-Lauf, bis die Rueckholung vollstaendig ist)"
}

side_root_ok() {   # Nebenablage-Dataset anlegen und Lage pruefen
  local ds="$1" m
  if ! ds_exists "$ds"; then
    "$ZFS" create -p "$ds" || { say "FEHLER: kann $ds nicht anlegen"; return 1; }
    say "Nebenablage angelegt: $ds"
  fi
  m="$(ds_mnt "$ds")"
  valid_abs "$m" || { say "FEHLER: Nebenablage $ds hat keinen gueltigen Einhaengepunkt ($m)"; return 1; }
  target_on "$m" "$ds" || return 1
  SIDE_MNT["$ds"]="$m"
}

do_box_side() {
  progress "Vorpruefung"
  rm -f "$SDIR/side-complete"
  check_sources || exit $EX_PRE
  local -A SIDE_MNT=()
  local i need=0 avail ds
  for ((i = 0; i < N; i++)); do need=$(( need + I_EST[i] )); done
  ds="${I_SIDEDS[0]}"
  if (( need > 0 )); then
    avail="$("$ZFS" get -Hp -o value available "${ds%%/*}" 2>/dev/null || echo 0)"
    if [[ "$avail" =~ ^[0-9]+$ ]] && (( avail < need + need / 20 )); then
      die $EX_PRE "zu wenig Platz: benoetigt ca. $need Bytes, frei $avail"
    fi
  fi
  for ((i = 0; i < N; i++)); do
    [[ -n "${SIDE_MNT[${I_SIDEDS[$i]}]:-}" ]] || side_root_ok "${I_SIDEDS[$i]}" || exit $EX_PRE
    no_symlink "${I_SIDE[$i]}" || exit $EX_PRE
    if [[ "${I_SIDE[$i]}" != "${SIDE_MNT[${I_SIDEDS[$i]}]}"/* ]]; then
      die $EX_PRE "Nebenablage ${I_SIDE[$i]} liegt nicht unter ${SIDE_MNT[${I_SIDEDS[$i]}]}"
    fi
  done
  for ((i = 0; i < N; i++)); do
    transfer_item "$i" "${KINDS[$i]}" || finish $EX_DATA "Uebertragung von ${I_DEST[$i]} fehlgeschlagen – Nebenablage unvollstaendig, fortsetzen moeglich."
  done
  rm -rf "$(RES_DIR)"
  : > "$SDIR/side-complete"
  finish 0 "Nebenablage vollstaendig: $(printf '%s ' "${I_SIDE[@]}")"
}

do_to_orig() {   # box-orig | side-orig | undo
  local i s
  progress "Vorpruefung"
  if [[ "$ACTION" == side-orig && ! -f "$SDIR/side-complete" ]]; then
    die $EX_PRE "Nebenablage von $ID ist nicht vollstaendig – erst die Rueckholung in die Nebenablage abschliessen"
  fi
  check_sources || exit $EX_PRE
  check_children || exit $EX_PRE
  check_mounts || exit $EX_PRE
  set_block || exit $EX_PRE

  progress "Dienste stoppen"
  for s in ${SERVICES[@]+"${SERVICES[@]}"}; do
    if ! svc_stop "$s"; then
      if [[ "$BLOCK_NEW" == 1 ]]; then
        # Frischer Lauf, noch nichts geaendert: wieder starten, was gestoppt wurde.
        local t; for t in ${SERVICES[@]+"${SERVICES[@]}"}; do svc_start "$t" || true; [[ "$t" == "$s" ]] && break; done
        rm -f "$SDIR"/svc-* "$BLOCK_FILE"
        finish $EX_SVC "Dienst $s liess sich nicht sicher stoppen – nichts veraendert."
      fi
      finish $EX_SVC "Dienst $s liess sich nicht sicher stoppen. Fortsetzung einer unvollstaendigen Rueckholung: Dienste bleiben, wie sie sind, Backup-Sperre bleibt."
    fi
  done

  if [[ "$ACTION" != undo ]]; then
    progress "Sicherungs-Snapshots"
    local -A seen=()
    for ((i = 0; i < N; i++)); do
      local d="${I_SNAPDS[$i]}"
      [[ -n "$d" && -z "${seen[$d]:-}" ]] || continue
      seen["$d"]=1
      if ! ds_exists "$d"; then die $EX_PRE "Dataset $d fehlt"; fi
      # Angelegte Sicherungs-Snapshots werden vermerkt. Fehlt ein vermerkter
      # spaeter, wird er NICHT neu angelegt: der Bestand ist dann womoeglich schon
      # veraendert und taugte nicht mehr als Rueckweg (Codex-Befund zu #22).
      if snap_exists "$d@${SNAP_PREFIX}$ID"; then
        say "Sicherungs-Snapshot vorhanden: $d@${SNAP_PREFIX}$ID (bleibt unveraendert)"
        grep -qxF -- "$d" "$SDIR/snapshots" 2>/dev/null || printf '%s\n' "$d" >> "$SDIR/snapshots"
      elif grep -qxF -- "$d" "$SDIR/snapshots" 2>/dev/null; then
        die $EX_PRE "Sicherungs-Snapshot $d@${SNAP_PREFIX}$ID fehlt – ein neuer zeigte womoeglich schon veraenderte Daten; Rueckholung nicht fortgesetzt"
      else
        "$ZFS" snapshot "$d@${SNAP_PREFIX}$ID" || die $EX_PRE "Snapshot $d@${SNAP_PREFIX}$ID"
        printf '%s\n' "$d" >> "$SDIR/snapshots"
        say "Sicherungs-Snapshot: $d@${SNAP_PREFIX}$ID"
      fi
    done
    for ((i = 0; i < N; i++)); do
      local c="${I_CREATE[$i]}"
      [[ -n "$c" ]] || continue
      if ds_exists "$c"; then
        if [[ ! -f "$SDIR/created" ]] || ! grep -qxF -- "$c" "$SDIR/created"; then
          die $EX_PRE "$c existiert inzwischen, war bei der Planung nicht vorhanden – neu planen"
        fi
      else
        "$ZFS" create -p "$c" || { die $EX_PRE "kann $c nicht anlegen"; }
        printf '%s\n' "$c" >> "$SDIR/created"
        say "Dataset angelegt: $c (war nicht vorhanden)"
      fi
      [[ "$(ds_mnt "$c")" == "${I_TGT[$i]}" ]] || { die $EX_PRE "$c ist nicht unter ${I_TGT[$i]} eingehaengt"; }
      target_on "${I_TGT[$i]}" "$c" || exit $EX_PRE
    done
  fi

  # Ab hier aendert sich der Originalort: Fortschritt anderer Aktionen dorthin
  # ist ungueltig (Codex-Befund zu #22: nach Zurueckrollen haette ein erneutes
  # Umschalten fertige Teile uebersprungen und den alten Stand stehen lassen).
  local a
  for a in box-orig side-orig undo; do [[ "$a" == "$ACTION" ]] || rm -rf "${SDIR:?}/done-$a"; done
  for ((i = 0; i < N; i++)); do
    if [[ "${KINDS[$i]}" == "-" ]]; then
      say "[$((i+1))/$N] ${I_DEST[$i]}: kein Sicherungs-Snapshot (Ort war vorher nicht vorhanden) – bleibt wie er ist"
      continue
    fi
    CHANGED=1
    transfer_item "$i" "${KINDS[$i]}" \
      || finish $EX_DATA "Uebertragung von ${I_DEST[$i]} fehlgeschlagen. Originalort unvollstaendig, Dienste gestoppt, Backup-Sperre bleibt: fortsetzen oder zurueckrollen."
  done

  progress "Dienste starten und pruefen"
  local bad=()
  for s in ${SERVICES[@]+"${SERVICES[@]}"}; do svc_start "$s" || bad+=("$s"); done
  if (( ${#bad[@]} > 0 )); then
    finish $EX_SVC "Daten vollstaendig, aber Dienst-Pruefung fehlgeschlagen: ${bad[*]}. Backup-Sperre bleibt bis zur Klaerung."
  fi
  rm -f "$SDIR"/svc-* ; rm -rf "$(RES_DIR)"
  if [[ -f "$BLOCK_FILE" && "$(cut -d' ' -f1 "$BLOCK_FILE")" == "$ID" ]]; then rm -f "$BLOCK_FILE"; say "Backup-Sperre aufgehoben"; fi
  case "$ACTION" in
    undo) finish 0 "Zurueckgerollt auf den Stand vor der Rueckholung $ID." ;;
    *) finish 0 "Originalort vollstaendig zurueckgeholt, Dienste geprueft." ;;
  esac
}

do_cleanup() {
  if [[ -f "$BLOCK_FILE" && "$(cut -d' ' -f1 "$BLOCK_FILE")" == "$ID" ]]; then
    die $EX_PRE "Rueckholung $ID ist unvollstaendig (Backup-Sperre) – Aufraeumen wuerde den Rueckweg loeschen"
  fi
  local i ds snap parent
  local -A seen=()
  for ((i = 0; i < N; i++)); do
    ds="${I_SIDEDS[$i]}"; [[ -z "${seen[$ds]:-}" ]] || continue; seen["$ds"]=1
    if ds_exists "$ds"; then
      "$ZFS" destroy -r "$ds" || { die $EX_DATA "Nebenablage $ds laesst sich nicht loeschen"; }
      say "Nebenablage geloescht: $ds"
    fi
    parent="${ds%/*}"
    if ds_exists "$parent" && [[ "$("$ZFS" list -H -o name -r -d 1 "$parent" 2>/dev/null | wc -l)" -le 1 ]]; then
      "$ZFS" destroy "$parent" && say "Leeres $parent entfernt"
    fi
  done
  while IFS= read -r snap; do
    [[ "$snap" == *"@${SNAP_PREFIX}$ID" ]] || continue
    "$ZFS" destroy "$snap" || { die $EX_DATA "Snapshot $snap laesst sich nicht loeschen"; }
    say "Sicherungs-Snapshot geloescht: $snap"
  done < <("$ZFS" list -H -t snapshot -o name 2>/dev/null)
  RESULT_RC=0; RESULT_MSG="Aufgeraeumt"
  say "ERGEBNIS: Rueckholung $ID aufgeraeumt"
  local d="$SDIR"; SDIR=""
  rm -rf -- "${d:?}"
  exit 0
}

say "Rueckholung $ID: Aktion $ACTION, Quelle ${SNAP:-aktueller Stand}, $N Eintraege, Dienste: ${SERVICES[*]:-keine}"
case "$ACTION" in
  box-side) do_box_side ;;
  box-orig|side-orig|undo) do_to_orig ;;
  cleanup) do_cleanup ;;
esac
