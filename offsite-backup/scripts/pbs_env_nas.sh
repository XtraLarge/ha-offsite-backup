#!/usr/bin/env bash
# PBS-Pruefumgebung auf der Offsite-Kopie des PBS-Datenspeichers. Laeuft auf dem
# Proxmox-/ZFS-Host, gestartet vom Add-on (pbs_env.py) per ssh.
#
# Aktionen (PBS_ENV_ACTION):
#   start   Container aus der vzdump-Sicherung des PBS anlegen (VMID
#           PBS_ENV_VMID, Standard 9901). Datenspeicher = Nebenablage einer
#           Rueckholung, Netz per DHCP, Datenspeicher nur lesend, keine Jobs.
#           Danach ein PVE-Speicher (PBS-OFFSITE) mit den Anmeldedaten des
#           echten PBS-Speichers zum Durchsehen und Wiederherstellen.
#   verify  alle Sicherungen im Pruef-PBS pruefen (liest jeden Chunk)
#   status  Zustand als JSON (aendert nichts)
#   stop    PVE-Speicher entfernen, Container loeschen. Die Nebenablage bleibt
#           (Aufraeumen unter "Offsite zurueckholen").
#
# Sicherheitsregeln:
#  * Nie der echte Datenspeicher: alle Einbindungen und rohen LXC-Eintraege aus
#    der Sicherung werden vor dem ersten Start entfernt, eingebunden wird nur die
#    Nebenablage (auf dem Dataset <pool>/OffsiteRestore/<id>). Vor dem Start wird
#    die fertige Konfiguration geprueft.
#  * Angelegt wird nur auf einer freien VMID; geloescht wird nur ein Container
#    mit der Marke "offsite-pruefung".
#  * Die VMID wird aus allen Sicherungsjobs "alle Gaeste" ausgenommen.
#  * Der PVE-Speicher wird nur entfernt, wenn ihn die Pruefumgebung angelegt hat.
#  * Scheitert der Start, wird alles Angelegte wieder entfernt.
# Ausgabe: Protokollzeilen, zum Schluss eine Zeile "PBS_ENV_RESULT <json>".
set -euo pipefail

ts() { date '+%F %T'; }
say() { echo "$(ts): $*"; }

ACTION="${PBS_ENV_ACTION:-status}"
STATE_ROOT="${RESTORE_STATE_ROOT:-/var/lib/offsite-restore}"
STATE="$STATE_ROOT/pbs-env.json"
ENV_LOCK="${PBS_ENV_LOCK:-/run/lock/offsite-pbs-env.lock}"
JOB_LOCK="${OFFSITE_JOB_LOCK:-/run/lock/offsite-job.lock}"
VMID="${PBS_ENV_VMID:-9901}"
SRC_VMID="${PBS_VMID:-0}"
STORE="${PBS_STORE:-}"
RID="${PBS_ENV_ID:-}"
SIDE="${PBS_ENV_SIDE:-}"
DUMP="${PBS_ENV_DUMP:-}"
OS_STORAGE="${PBS_ENV_OS_STORAGE:-local-lvm}"
NEW_ST="${PBS_ENV_STORAGE:-PBS-OFFSITE}"
TPL_ST="${PBS_ENV_TPL_STORAGE:-}"
HOST_NEW="${PBS_ENV_HOSTNAME:-pbs-offsite-pruefung}"
CORES="${PBS_ENV_CORES:-4}"
MEMORY="${PBS_ENV_MEMORY:-4096}"
MARK="offsite-pruefung"
# Austauschbar fuer die Tests (tests/pbs_env_test.sh).
PCT="${PCT_BIN:-pct}"
PVESH="${PVESH_BIN:-pvesh}"
PVESM="${PVESM_BIN:-pvesm}"
FINDMNT="${FINDMNT_BIN:-findmnt}"
PGREP="${PGREP_BIN:-pgrep}"
PVE_DIR="${PVE_DIR:-/etc/pve}"
LXC_DIR="${LXC_DIR:-/var/lib/lxc}"
IP_WAIT="${PBS_ENV_IP_WAIT:-180}"
SVC_WAIT="${PBS_ENV_SVC_WAIT:-180}"
ST_WAIT="${PBS_ENV_ST_WAIT:-60}"
POLL="${PBS_ENV_POLL:-3}"

RESULT_OK=false
RESULT_MSG=""
DSPATH=""          # Pfad des Datenspeichers im Container (datastore.cfg)
DSSIDE=""          # derselbe Datenspeicher in der Nebenablage
SRC_BINDS=""       # Einbindungen aus der Sicherung: Quelle<TAB>Ziel im Container
EXTRA='{}'
CREATED=0          # Container in diesem Lauf angelegt
ST_CREATED=0       # PVE-Speicher in diesem Lauf angelegt
MOUNTED=0          # Root-Dateisystem per pct mount eingehaengt

state_json() { if [[ -s "$STATE" ]] && jq -e . "$STATE" >/dev/null 2>&1; then cat "$STATE"; else echo null; fi; }
emit() {
  local st; st="$(state_json)"
  printf 'PBS_ENV_RESULT %s\n' "$(jq -cn --argjson ok "$RESULT_OK" --arg msg "$RESULT_MSG" \
    --argjson state "$st" --argjson extra "$EXTRA" '{ok:$ok, msg:$msg, state:$state} + $extra')"
}
die() { RESULT_MSG="$*"; say "FEHLER: $*"; exit 2; }
done_ok() { RESULT_OK=true; RESULT_MSG="$*"; say "$*"; exit 0; }

state_set() {   # jq-Ausdruck mit $a ... auf den Zustand anwenden
  local expr="$1"; shift
  local cur; cur="$(state_json)"; [[ "$cur" == null ]] && cur='{}'
  jq "$@" "$expr" <<<"$cur" > "$STATE.tmp" && mv -f "$STATE.tmp" "$STATE"
}

valid_abs() {
  local p="$1"
  [[ "$p" == /* && "$p" != */ && "$p" != *//* && "$p" != *\\* && "$p" != *$'\n'* ]] || return 1
  [[ "$p/" != */./* && "$p/" != */../* ]] || return 1
  [[ "${p#/}" == */* ]]
}
under() { [[ "$2" == "$1" || "$2" == "$1"/* ]]; }

# --- PVE-Hilfen ------------------------------------------------------------------
conf_file() { printf '%s/lxc/%s.conf' "$PVE_DIR" "$1"; }
conf_main() { awk '/^\[/{exit} {print}' "$(conf_file "$1")" 2>/dev/null; }
conf_get() { conf_main "$1" | awk -v k="$2:" '$1 == k { sub(/^[^:]*:[ \t]*/, ""); print; exit }'; }
# Container der Pruefumgebung: Konfiguration auf diesem Knoten mit unserer Marke.
ours() { [[ -f "$(conf_file "$VMID")" ]] && grep -qx "$MARK" <<<"$(conf_get "$VMID" tags | tr ';, ' '\n\n\n')"; }
ct_status() { "$PCT" status "$VMID" 2>/dev/null | awk '{print $2}'; }
vmid_used() {   # 0 belegt, 1 frei; Abbruch, wenn nicht pruefbar
  local js
  js="$("$PVESH" get /cluster/resources --type vm --output-format json 2>/dev/null)" || die "VMID-Pruefung nicht moeglich (pvesh)"
  jq -e 'type == "array"' <<<"$js" >/dev/null 2>&1 || die "VMID-Pruefung nicht moeglich (Antwort)"
  jq -e --argjson v "$VMID" 'any(.[]; (.vmid|tostring) == ($v|tostring))' <<<"$js" >/dev/null
}
st_sect() {   # Name des PVE-Speichers -> Typ (leer, wenn es ihn nicht gibt)
  awk -v n="$1" '/^[A-Za-z0-9]+: / { t = $1; sub(/:$/, "", t); if ($2 == n) { print t; exit } }' "$PVE_DIR/storage.cfg" 2>/dev/null
}
st_get() {   # Speicher Schluessel -> Wert
  awk -v n="$1" -v k="$2" '/^[A-Za-z0-9]+: / { on = ($2 == n); next } on && $1 == k { sub(/^[ \t]+[^ \t]+[ \t]*/, ""); print; exit }' \
    "$PVE_DIR/storage.cfg" 2>/dev/null
}
st_status() {   # active | inactive | absent
  [[ -n "$(st_sect "$NEW_ST")" ]] || { echo absent; return 0; }
  local s; s="$("$PVESM" status --storage "$NEW_ST" 2>/dev/null | awk -v n="$NEW_ST" '$1 == n {print $3; exit}')" || true
  [[ "$s" == active ]] && echo active || echo inactive
}
pbs_api() { "$PCT" exec "$VMID" -- proxmox-backup-debug api "$@" --output-format json; }
env_ip() {
  "$PCT" exec "$VMID" -- ip -4 -o addr show dev eth0 scope global 2>/dev/null \
    | awk '{ split($4, a, "/"); print a[1]; exit }'
}
# Quellen aller Einbindungen eines Containers (rohe Eintraege und mpN)
binds_of() {
  conf_main "$1" | awk '
    $1 == "lxc.mount.entry:" && $2 ~ /^\// { print $2 }
    $1 ~ /^mp[0-9]+:$/ { split($2, a, ","); if (a[1] ~ /^\//) print a[1] }'
}

# Laufzeit-Reste von LXC (rules.seccomp, passthrough) laesst PVE beim Loeschen
# stehen. Nur entfernen, wenn es den Container nicht mehr gibt und darunter
# nichts eingehaengt ist (Live-Befund 2026-12-22).
lxc_leftovers() {
  local d="$LXC_DIR/$VMID"
  [[ -d "$d" && ! -L "$d" && ! -f "$(conf_file "$VMID")" ]] || return 0
  [[ -z "$(awk -v p="$d" '$2 == p || index($2, p "/") == 1' /proc/mounts 2>/dev/null)" ]] || return 0
  rm -rf --one-file-system -- "${d:?}"
}

# --- Abschluss -------------------------------------------------------------------
# Scheitert der Start, wird alles in diesem Lauf Angelegte wieder entfernt.
rollback() {
  set +e
  say "Start gescheitert – entferne, was angelegt wurde"
  if (( MOUNTED )); then "$PCT" unmount "$VMID" >/dev/null 2>&1; fi
  if (( ST_CREATED )) && [[ -n "$(st_sect "$NEW_ST")" ]]; then
    "$PVESM" remove "$NEW_ST" >/dev/null 2>&1 && say "PVE-Speicher $NEW_ST entfernt"
    rm -f "$PVE_DIR/priv/storage/$NEW_ST.pw" "$PVE_DIR/priv/storage/$NEW_ST.enc"
  fi
  if (( CREATED )) && ours; then
    "$PCT" stop "$VMID" >/dev/null 2>&1
    "$PCT" destroy "$VMID" >/dev/null 2>&1 && say "Container $VMID geloescht"
    lxc_leftovers
  fi
  if (( CREATED )) && [[ -f "$(conf_file "$VMID")" ]]; then
    say "Container $VMID besteht noch – bitte \"Beenden\" ausfuehren"
  else
    rm -f "$STATE"
  fi
  set -e
}
on_exit() {
  local rc=$?
  trap - EXIT
  if [[ "$ACTION" == start && "$RESULT_OK" != true && "$CREATED$ST_CREATED" != 00 ]]; then rollback; fi
  if (( MOUNTED )); then "$PCT" unmount "$VMID" >/dev/null 2>&1 || true; fi
  [[ -n "$RESULT_MSG" ]] || RESULT_MSG="abgebrochen (rc=$rc)"
  emit
  exit "$rc"
}
trap on_exit EXIT
trap 'RESULT_MSG="Abbruch-Signal"; exit 130' HUP INT TERM

[[ "$VMID" =~ ^[1-9][0-9]{2,8}$ ]] || die "ungueltige VMID '$VMID'"
[[ "$NEW_ST" =~ ^[A-Za-z][A-Za-z0-9_.-]*$ ]] || die "ungueltiger Speichername '$NEW_ST'"
mkdir -p "$STATE_ROOT"; chmod 700 "$STATE_ROOT"

# --- status ----------------------------------------------------------------------
do_status() {
  local ct="absent" st upid vs='null' tail=""
  if [[ -f "$(conf_file "$VMID")" ]]; then
    if ours; then ct="$(ct_status)"; [[ -n "$ct" ]] || ct=unknown; else ct=foreign; fi
  fi
  st="$(st_status)"
  upid="$(jq -r '.verify_upid // ""' <<<"$(state_json)" 2>/dev/null || true)"
  if [[ -n "$upid" && "$ct" == running ]]; then
    vs="$(pbs_api get "/nodes/localhost/tasks/$upid/status" 2>/dev/null)" || vs='null'
    jq -e . <<<"$vs" >/dev/null 2>&1 || vs='null'
    tail="$("$PCT" exec "$VMID" -- sh -c 'f=$(find /var/log/proxmox-backup/tasks -type f -name "$1" 2>/dev/null | head -n1); [ -n "$f" ] && tail -n 6 "$f"' _ "$upid" 2>/dev/null || true)"
  fi
  EXTRA="$(jq -cn --arg ct "$ct" --arg st "$st" --argjson vs "$vs" --arg tail "$tail" --arg vmid "$VMID" --arg name "$NEW_ST" \
    '{ct:$ct, storage:$st, storage_name:$name, vmid:($vmid|tonumber), verify:$vs, verify_tail:$tail}')"
  RESULT_OK=true; RESULT_MSG="ok"
  exit 0
}

# --- start -------------------------------------------------------------------------
check_inputs() {
  [[ "$RID" =~ ^[0-9]{8}-[0-9]{6}$ ]] || die "ungueltige Rueckhol-ID '$RID'"
  [[ "$SRC_VMID" =~ ^[1-9][0-9]*$ ]] || die "VMID des PBS (pbs_lxc_vmid) fehlt"
  [[ "$STORE" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || die "ungueltiger Datenspeicher '$STORE'"
  [[ "$OS_STORAGE" =~ ^[A-Za-z][A-Za-z0-9_.-]*$ ]] || die "ungueltiger Storage '$OS_STORAGE'"
  [[ "$CORES" =~ ^[1-9][0-9]?$ && "$MEMORY" =~ ^[1-9][0-9]{2,6}$ ]] || die "ungueltige Groesse"
  [[ "$HOST_NEW" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || die "ungueltiger Hostname"
  (( VMID != SRC_VMID )) || die "VMID der Pruefumgebung = VMID des PBS"

  # Nebenablage: vollstaendig, im Plan dieser Rueckholung, auf deren Dataset
  [[ -f "$STATE_ROOT/$RID/side-complete" ]] \
    || die "Nebenablage $RID ist nicht vollstaendig – zuerst die Rueckholung in die Nebenablage abschliessen"
  valid_abs "$SIDE" || die "ungueltige Nebenablage '$SIDE'"
  jq -e --arg s "$SIDE" 'any(.items[]; .side == $s)' "$STATE_ROOT/$RID/plan.json" >/dev/null 2>&1 \
    || die "$SIDE gehoert nicht zur Rueckholung $RID"
  [[ -d "$SIDE" && ! -L "$SIDE" ]] || die "Nebenablage $SIDE fehlt"
  [[ "$(realpath -e -- "$SIDE")" == "$SIDE" ]] || die "Nebenablage $SIDE fuehrt ueber eine Verknuepfung"
  # Die Quelle kann der Datenspeicher selbst sein oder ihn enthalten (z. B.
  # ZPool/PBS mit dem Datenspeicher unter NAS); genau zugeordnet wird nach dem
  # Anlegen (resolve_dsside), hier nur: es gibt einen.
  [[ -n "$(find "$SIDE" -maxdepth 4 -type d -name .chunks -print -quit 2>/dev/null)" ]] \
    || die "in $SIDE liegt kein PBS-Datenspeicher (.chunks fehlt)"
  local src
  src="$("$FINDMNT" -n -o SOURCE --target "$SIDE" 2>/dev/null | head -n1)"
  [[ "$src" =~ ^[A-Za-z0-9_.:-]+/OffsiteRestore/${RID}$ ]] \
    || die "$SIDE liegt nicht auf dem Nebenablage-Dataset .../OffsiteRestore/$RID (sondern '${src:-?}')"
  # nie ein Pfad, den der echte PBS eingebunden hat (auch nicht darueber/darunter)
  local b rb
  while IFS= read -r b; do
    [[ -n "$b" ]] || continue
    rb="$(realpath -m -- "$b")"
    if under "$rb" "$SIDE" || under "$SIDE" "$rb"; then die "$SIDE ueberschneidet sich mit der Einbindung $b des PBS $SRC_VMID"; fi
  done < <(binds_of "$SRC_VMID")

  valid_abs "$DUMP" && [[ -f "$DUMP" && ! -L "$DUMP" ]] || die "vzdump-Datei '$DUMP' fehlt"
  [[ "$(basename -- "$DUMP")" =~ ^vzdump-lxc-${SRC_VMID}-[0-9]{4}_[0-9]{2}_[0-9]{2}-[0-9]{2}_[0-9]{2}_[0-9]{2}\.tar(\.(zst|gz|lzo))?$ ]] \
    || die "$DUMP ist keine vzdump-Sicherung des PBS $SRC_VMID"

  # Vorlage fuer den PVE-Speicher: der Speicher des echten PBS (Typ pbs, gleicher Datenspeicher)
  if [[ -z "$TPL_ST" ]]; then
    local c
    c="$(awk -v store="$STORE" -v new="$NEW_ST" '
      function flush() { if (t == "pbs" && ds == store && n != new) print n }
      /^[A-Za-z0-9]+: / { flush(); t = $1; sub(/:$/, "", t); n = $2; ds = ""; next }
      $1 == "datastore" { ds = $2 }
      END { flush() }' "$PVE_DIR/storage.cfg" 2>/dev/null)"
    [[ -n "$c" ]] || die "kein PVE-Speicher (pbs) fuer den Datenspeicher $STORE gefunden"
    [[ "$(wc -l <<<"$c")" == 1 ]] || die "mehrere PVE-Speicher fuer $STORE – Vorlage nicht eindeutig: $(tr '\n' ' ' <<<"$c")"
    TPL_ST="$c"
  fi
  [[ "$(st_sect "$TPL_ST")" == pbs ]] || die "Vorlage $TPL_ST ist kein PBS-Speicher"
  [[ -n "$(st_get "$TPL_ST" username)" ]] || die "Vorlage $TPL_ST ohne Benutzer"
  [[ -s "$PVE_DIR/priv/storage/$TPL_ST.pw" ]] || die "Anmeldedaten von $TPL_ST fehlen"
  [[ -z "$(st_sect "$NEW_ST")" ]] || die "PVE-Speicher $NEW_ST gibt es schon"
}

# VMID aus allen Sicherungsjobs "alle Gaeste" ausnehmen (bleibt dauerhaft).
ensure_excluded() {
  local js id ex
  js="$("$PVESH" get /cluster/backup --output-format json 2>/dev/null)" || die "Sicherungsjobs nicht lesbar"
  while IFS=$'\t' read -r id ex; do
    [[ -n "$id" ]] || continue
    if grep -qx "$VMID" <<<"$(tr ', ' '\n\n' <<<"$ex")"; then continue; fi
    say "Sicherungsjob $id: VMID $VMID wird ausgenommen"
    "$PVESH" set "/cluster/backup/$id" --exclude "${ex:+$ex,}$VMID" >/dev/null 2>&1 || die "Sicherungsjob $id nicht aenderbar"
  done < <(jq -r '.[] | select(.all == 1 or .all == "1" or .all == true) | [.id, (.exclude // "")] | @tsv' <<<"$js")
  js="$("$PVESH" get /cluster/backup --output-format json 2>/dev/null)" || die "Sicherungsjobs nicht lesbar"
  jq -e --arg v "$VMID" '[.[] | select(.all == 1 or .all == "1" or .all == true)
      | ((.exclude // "") | gsub(" "; "") | split(",") | index($v))] | all(. != null)' <<<"$js" >/dev/null \
    || die "VMID $VMID ist nicht in allen Sicherungsjobs ausgenommen"
}

# Konfiguration der Pruef-PBS im Root-Dateisystem (vor dem ersten Start):
# Datenspeicher nur lesend, keine Zeitplaene und Jobs, keine Update-Meldungen.
prepare_rootfs() {
  local out root cfg tmp f
  out="$("$PCT" mount "$VMID" 2>&1)" || die "pct mount: $out"
  MOUNTED=1
  root="$(sed -n "s/.* in '\(.*\)'.*/\1/p" <<<"$out" | head -n1)"
  [[ -n "$root" ]] || root="/var/lib/lxc/$VMID/rootfs"
  [[ -d "$root/etc/proxmox-backup" ]] || die "kein PBS im Container (etc/proxmox-backup fehlt)"
  cfg="$root/etc/proxmox-backup/datastore.cfg"
  DSPATH="$(awk -v s="$STORE" '$1 == "datastore:" { on = ($2 == s); next } /^[^ \t]/ { on = 0 } on && $1 == "path" { print $2; exit }' "$cfg")"
  valid_abs "$DSPATH" || die "Pfad des Datenspeichers $STORE im Container nicht gefunden"
  tmp="$(mktemp)"
  # In-Place schreiben (cat >): Eigentuemer und Rechte im Container bleiben.
  awk -v s="$STORE" '
    /^[^ \t].*: / { on = ($1 == "datastore:" && $2 == s); print; if (on) print "\tmaintenance-mode type=read-only"; next }
    on && $1 ~ /^(gc-schedule|prune-schedule|verify-new|maintenance-mode|keep-(last|hourly|daily|weekly|monthly|yearly))$/ { next }
    { print }' "$cfg" > "$tmp"
  cat "$tmp" > "$cfg"; rm -f "$tmp"
  grep -qx $'\tmaintenance-mode type=read-only' "$cfg" || die "Schreibschutz nicht gesetzt"
  for f in verification prune sync tape-job; do
    if [[ -f "$root/etc/proxmox-backup/$f.cfg" ]]; then : > "$root/etc/proxmox-backup/$f.cfg"; fi
  done
  mkdir -p "$root/etc/systemd/system"
  ln -sfn /dev/null "$root/etc/systemd/system/proxmox-backup-daily-update.timer"
  "$PCT" unmount "$VMID" >/dev/null 2>&1 || die "pct unmount fehlgeschlagen"
  MOUNTED=0
  say "Pruef-PBS vorbereitet: $STORE ($DSPATH) nur lesend, Zeitplaene und Jobs entfernt"
}

# Container-Konfiguration: Marke, kein Autostart, DHCP, nur die Nebenablage.
prepare_config() {
  local f k net0 new p tmp
  f="$(conf_file "$VMID")"
  "$PCT" set "$VMID" --onboot 0 --tags "$MARK" --hostname "$HOST_NEW" --cores "$CORES" --memory "$MEMORY" \
    --description "Offsite-Pruefumgebung (Add-on Offsite Backup) auf Nebenablage $RID – wird beim Beenden geloescht" >/dev/null \
    || die "pct set fehlgeschlagen"
  # Einbindungen der Sicherung merken (fuer die Zuordnung des Datenspeichers),
  # danach weitere Netzwerkkarten und Einbindungen entfernen
  SRC_BINDS="$(conf_main "$VMID" | awk '
    $1 == "lxc.mount.entry:" && $2 ~ /^\// { t = $3; if (t !~ /^\//) t = "/" t; print $2 "\t" t }
    $1 ~ /^mp[0-9]+:$/ { n = split($2, a, ","); mp = ""
                         for (i = 2; i <= n; i++) if (a[i] ~ /^mp=/) mp = substr(a[i], 4)
                         if (a[1] ~ /^\// && mp != "") print a[1] "\t" mp }')"
  for k in $(conf_main "$VMID" | awk -F: '$1 ~ /^(net[1-9][0-9]*|mp[0-9]+|dev[0-9]+)$/ {print $1}'); do
    "$PCT" set "$VMID" --delete "$k" >/dev/null || die "pct set --delete $k fehlgeschlagen"
  done
  # rohe LXC-Eintraege (lxc.mount.entry u. a.) – dafuer gibt es kein pct-Kommando
  tmp="$(mktemp)"
  awk 'BEGIN { main = 1 } /^\[/ { main = 0 } main && /^lxc\./ { next } { print }' "$f" > "$tmp"
  cat "$tmp" > "$f"; rm -f "$tmp"
  net0="$(conf_get "$VMID" net0)"
  [[ -n "$net0" ]] || die "Container ohne Netzwerk"
  new=""
  IFS=, read -ra parts <<<"$net0"
  for p in "${parts[@]}"; do case "$p" in ip=*|gw=*|ip6=*|gw6=*) ;; *) new="${new:+$new,}$p" ;; esac; done
  "$PCT" set "$VMID" --net0 "$new,ip=dhcp" >/dev/null || die "Netzwerk nicht umstellbar"
}
# Erst nachdem alle alten Einbindungen entfernt sind und der Pfad des
# Datenspeichers im Container feststeht.
# Wo liegt der Datenspeicher in der Nebenablage? Pfad im Container (DSPATH)
# ueber die Einbindungen der Sicherung auf den Host abbilden (z. B. /PBS/NAS ->
# /ZPool/PBS/NAS), dann relativ zum Originalort der Quelle in die Nebenablage.
resolve_dsside() {
  local src tgt h="" target
  while IFS=$'\t' read -r src tgt; do
    [[ -n "$src" && -n "$tgt" ]] || continue
    tgt="${tgt%/}"
    [[ -n "$tgt" ]] || continue
    if [[ "$DSPATH" == "$tgt" || "$DSPATH" == "$tgt"/* ]]; then h="$src${DSPATH#"$tgt"}"; break; fi
  done <<<"$SRC_BINDS"
  target="$(jq -r --arg s "$SIDE" '[.items[] | select(.side == $s) | .target][0] // ""' "$STATE_ROOT/$RID/plan.json" 2>/dev/null || true)"
  if [[ -n "$h" && -n "$target" ]] && under "$target" "$h"; then
    DSSIDE="$SIDE${h#"$target"}"
    [[ -d "$DSSIDE/.chunks" ]] || die "Datenspeicher $STORE ($h) liegt nicht in der Nebenablage ($DSSIDE fehlt)"
  elif [[ -d "$SIDE/.chunks" ]]; then
    DSSIDE="$SIDE"
  else
    die "Datenspeicher $STORE (${h:-$DSPATH}) liegt nicht in der Nebenablage${target:+ der Quelle $target}"
  fi
  valid_abs "$DSSIDE" && [[ -d "$DSSIDE/.chunks" && ! -L "$DSSIDE" ]] || die "$DSSIDE ist kein PBS-Datenspeicher (.chunks fehlt)"
  [[ "$(realpath -e -- "$DSSIDE")" == "$DSSIDE" ]] || die "$DSSIDE fuehrt ueber eine Verknuepfung"
  [[ "$("$FINDMNT" -n -o SOURCE --target "$DSSIDE" 2>/dev/null | head -n1)" =~ ^[A-Za-z0-9_.:-]+/OffsiteRestore/${RID}$ ]] \
    || die "$DSSIDE liegt nicht auf dem Nebenablage-Dataset"
  say "Datenspeicher in der Nebenablage: $DSSIDE"
}
attach_side() {
  "$PCT" set "$VMID" --mp0 "$DSSIDE,mp=$DSPATH" >/dev/null || die "Nebenablage nicht einbindbar"
}

verify_config() {
  local cfg mps b
  cfg="$(conf_main "$VMID")"
  ! grep -q '^lxc\.' <<<"$cfg" || die "rohe LXC-Eintraege noch vorhanden"
  mps="$(grep -E '^(mp[0-9]+|dev[0-9]+):' <<<"$cfg" || true)"
  [[ "$mps" == "mp0: $DSSIDE,mp=$DSPATH" ]] || die "Einbindungen nicht wie erwartet: ${mps:-keine}"
  while IFS= read -r b; do
    [[ -n "$b" ]] || continue
    [[ "$b" == "$DSSIDE" ]] || die "fremde Einbindung $b"
  done < <(binds_of "$VMID")
  grep -qE '^net0: .*ip=dhcp' <<<"$cfg" || die "Netzwerk nicht auf DHCP"
  ! grep -qE '^net0: .*(gw=|ip=[0-9])' <<<"$cfg" || die "feste Adresse im Netzwerk"
  ! grep -qE '^net[1-9]' <<<"$cfg" || die "weitere Netzwerkkarte vorhanden"
  grep -qx 'onboot: 0' <<<"$cfg" || die "Autostart nicht aus"
  say "Konfiguration geprueft: nur die Nebenablage eingebunden, DHCP, kein Autostart"
}

wait_for() {   # Sekunden Befehl...
  local max="$1" w=0; shift
  while ! "$@" >/dev/null 2>&1; do
    (( w >= max )) && return 1
    sleep "$POLL"; w=$(( w + POLL ))
  done
}
svc_up() {
  "$PCT" exec "$VMID" -- systemctl is-active --quiet proxmox-backup.service \
    && "$PCT" exec "$VMID" -- systemctl is-active --quiet proxmox-backup-proxy.service
}
have_ip() { [[ -n "$(env_ip)" ]]; }
st_active() { [[ "$(st_status)" == active ]]; }

do_start() {
  exec 7>"$ENV_LOCK"
  flock -n 7 || die "eine andere Aktion der Pruefumgebung laeuft"
  [[ ! -e "$STATE" ]] || die "die Pruefumgebung laeuft bereits (oder wurde nicht beendet) – zuerst beenden"
  if [[ -f "$(conf_file "$VMID")" ]] && ours; then die "Container $VMID der Pruefumgebung besteht noch – zuerst beenden"; fi
  check_inputs
  # Kurz unter der gemeinsamen Sperre: keine Rueckholung/kein Backup mitten im
  # Start, und der Zustand steht, bevor eine Rueckholung ihn pruefen kann.
  exec 8>"$JOB_LOCK"
  flock -w 30 8 || die "ein Offsite-Backup oder eine Rueckholung laeuft – spaeter erneut"
  if "$PGREP" -f 'restore_nas\.sh' >/dev/null 2>&1; then die "eine Rueckholung laeuft – spaeter erneut"; fi
  if vmid_used; then die "VMID $VMID ist im Cluster vergeben"; fi
  ensure_excluded
  state_set '{id:$id, vmid:($v|tonumber), side:$side, dump:$dump, store:$store, storage:$st, tpl:$tpl, phase:"anlegen",
              started:(now|floor), storage_created:false}' \
    --arg id "$RID" --arg v "$VMID" --arg side "$SIDE" --arg dump "$DUMP" --arg store "$STORE" --arg st "$NEW_ST" --arg tpl "$TPL_ST"
  exec 8>&-

  say "Lege Container $VMID aus $(basename -- "$DUMP") an (Storage $OS_STORAGE) ..."
  CREATED=1
  local out
  # Marke und "kein Autostart" schon beim Anlegen: auch ein Neustart des Hosts
  # mitten im Start darf den Container nie mit der alten Einbindung hochfahren.
  out="$("$PCT" restore "$VMID" "$DUMP" --storage "$OS_STORAGE" --unique 1 --onboot 0 --tags "$MARK" \
          --hostname "$HOST_NEW" 2>&1)" || { printf '%s\n' "$out" | tail -n 5; die "pct restore fehlgeschlagen"; }
  printf '%s\n' "$out" | tail -n 3
  prepare_config
  prepare_rootfs
  resolve_dsside
  attach_side
  verify_config
  state_set '.phase = "starten" | .dspath = $d | .dsside = $s' --arg d "$DSPATH" --arg s "$DSSIDE"

  say "Starte Container $VMID ..."
  "$PCT" start "$VMID" >/dev/null || die "Start fehlgeschlagen"
  wait_for "$IP_WAIT" have_ip || die "keine Adresse per DHCP nach ${IP_WAIT}s"
  local ip; ip="$(env_ip)"
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "ungueltige Adresse '$ip'"
  [[ "$ip" != "$(st_get "$TPL_ST" server)" ]] || die "Adresse $ip = Adresse des echten PBS"
  say "Adresse per DHCP: $ip"
  wait_for "$SVC_WAIT" svc_up || die "PBS-Dienste im Container nicht aktiv nach ${SVC_WAIT}s"
  local ds mm
  ds="$("$PCT" exec "$VMID" -- proxmox-backup-manager datastore show "$STORE" --output-format json 2>/dev/null)" || die "Datenspeicher $STORE im Pruef-PBS nicht lesbar"
  mm="$(jq -r '."maintenance-mode" // ""' <<<"$ds")"
  [[ "$mm" == *read-only* ]] || die "Datenspeicher nicht schreibgeschuetzt ('$mm')"

  # Inhalt: Sicherungen je Namespace
  local nss ns n counts='{}' total=0
  nss="$(pbs_api get "/admin/datastore/$STORE/namespace" 2>/dev/null)" || die "Namespaces nicht lesbar"
  while IFS= read -r ns; do
    if [[ -n "$ns" ]]; then n="$(pbs_api get "/admin/datastore/$STORE/snapshots" --ns "$ns" 2>/dev/null | jq 'length')" || n=""
    else n="$(pbs_api get "/admin/datastore/$STORE/snapshots" 2>/dev/null | jq 'length')" || n=""; fi
    [[ "$n" =~ ^[0-9]+$ ]] || die "Sicherungen in Namespace '${ns:-(Wurzel)}' nicht lesbar"
    counts="$(jq -c --arg k "$ns" --argjson n "$n" '. + {($k): $n}' <<<"$counts")"
    total=$(( total + n ))
  done < <(jq -r '.[].ns' <<<"$nss")
  (( total > 0 )) || die "keine Sicherungen im Datenspeicher der Nebenablage"
  say "Sicherungen im Pruef-PBS: $total ($(jq -r 'to_entries | map("\(if .key == "" then "Wurzel" else .key end): \(.value)") | join(", ")' <<<"$counts"))"

  # PVE-Speicher: Anmeldedaten wie beim echten PBS-Speicher; erst deaktiviert
  # anlegen (sonst prueft PVE ohne Passwort), dann Passwort, dann aktivieren.
  local fp user nsp nodes
  fp="$("$PCT" exec "$VMID" -- proxmox-backup-manager cert info 2>/dev/null | awk -F': ' '/^Fingerprint/ { print toupper($2); exit }')"
  [[ "$fp" =~ ^([0-9A-F]{2}:){31}[0-9A-F]{2}$ ]] || die "Zertifikat des Pruef-PBS nicht lesbar"
  user="$(st_get "$TPL_ST" username)"; nsp="$(st_get "$TPL_ST" namespace)"; nodes="$(st_get "$TPL_ST" nodes)"
  local args=(add pbs "$NEW_ST" --server "$ip" --datastore "$STORE" --username "$user" --fingerprint "$fp"
              --content backup --prune-backups keep-all=1 --disable 1)
  [[ -n "$nsp" ]] && args+=(--namespace "$nsp")
  [[ -n "$nodes" ]] && args+=(--nodes "$nodes")
  "$PVESM" "${args[@]}" >/dev/null || die "PVE-Speicher $NEW_ST nicht anlegbar"
  ST_CREATED=1
  state_set '.storage_created = true | .ip = $ip' --arg ip "$ip"
  cat "$PVE_DIR/priv/storage/$TPL_ST.pw" > "$PVE_DIR/priv/storage/$NEW_ST.pw"
  if [[ -s "$PVE_DIR/priv/storage/$TPL_ST.enc" ]]; then
    cat "$PVE_DIR/priv/storage/$TPL_ST.enc" > "$PVE_DIR/priv/storage/$NEW_ST.enc"
  fi
  "$PVESM" set "$NEW_ST" --disable 0 >/dev/null || die "PVE-Speicher $NEW_ST nicht aktivierbar"
  wait_for "$ST_WAIT" st_active || die "PVE-Speicher $NEW_ST nicht aktiv"

  state_set '.phase = "laeuft" | .ip = $ip | .url = ("https://" + $ip + ":8007") | .counts = $c | .total = ($t|tonumber) | .fingerprint = $fp
             | .namespace = $ns | .ready = (now|floor)' \
    --arg ip "$ip" --argjson c "$counts" --arg t "$total" --arg fp "$fp" --arg ns "$nsp"
  done_ok "Pruefumgebung bereit: https://$ip:8007, PVE-Speicher $NEW_ST${nsp:+ (Namespace $nsp)}, $total Sicherungen"
}

# --- verify ------------------------------------------------------------------------
do_verify() {
  exec 7>"$ENV_LOCK"
  flock -n 7 || die "eine andere Aktion der Pruefumgebung laeuft"
  [[ "$(jq -r '.phase // ""' <<<"$(state_json)")" == laeuft ]] || die "die Pruefumgebung laeuft nicht"
  ours && [[ "$(ct_status)" == running ]] || die "Container $VMID laeuft nicht"
  STORE="$(jq -r '.store // empty' <<<"$(state_json)")" || true
  [[ -n "$STORE" ]] || STORE="${PBS_STORE:-}"
  [[ "$STORE" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || die "ungueltiger Datenspeicher '$STORE'"
  local old upid
  old="$(jq -r '.verify_upid // ""' <<<"$(state_json)")"
  if [[ -n "$old" ]] && pbs_api get "/nodes/localhost/tasks/$old/status" 2>/dev/null | jq -e '.status == "running"' >/dev/null 2>&1; then
    die "die Pruefung laeuft bereits"
  fi
  # --ignore-verified false: sonst ueberspringt PBS kuerzlich (im echten PBS) gepruefte Sicherungen
  upid="$(pbs_api create "/admin/datastore/$STORE/verify" --ignore-verified false 2>&1)" || die "Pruefung nicht startbar: $(tail -n 2 <<<"$upid")"
  upid="$(tr -d '"\n ' <<<"$upid")"
  [[ "$upid" == UPID:* ]] || die "Pruefung nicht startbar: $upid"
  state_set '.verify_upid = $u | .verify_started = (now|floor)' --arg u "$upid"
  done_ok "Pruefung aller Sicherungen gestartet ($upid)"
}

# --- stop --------------------------------------------------------------------------
do_stop() {
  exec 7>"$ENV_LOCK"
  flock -w 60 7 || die "eine andere Aktion der Pruefumgebung laeuft"
  local st created
  st="$(state_json)"
  created="$(jq -r 'if . == null then false else (.storage_created // false) end' <<<"$st")"
  if [[ -n "$(st_sect "$NEW_ST")" ]]; then
    if [[ "$created" == true ]]; then
      "$PVESM" remove "$NEW_ST" >/dev/null || die "PVE-Speicher $NEW_ST nicht entfernbar"
      say "PVE-Speicher $NEW_ST entfernt"
    else
      say "Hinweis: PVE-Speicher $NEW_ST wurde nicht von der Pruefumgebung angelegt – bleibt"
    fi
  fi
  if [[ "$created" == true && -z "$(st_sect "$NEW_ST")" ]]; then
    rm -f "$PVE_DIR/priv/storage/$NEW_ST.pw" "$PVE_DIR/priv/storage/$NEW_ST.enc"
  fi
  if [[ -f "$(conf_file "$VMID")" ]]; then
    ours || die "VMID $VMID gehoert nicht zur Pruefumgebung – nichts geloescht"
    if [[ "$(ct_status)" == running ]]; then
      "$PCT" shutdown "$VMID" --timeout 60 >/dev/null 2>&1 || "$PCT" stop "$VMID" >/dev/null || die "Container $VMID nicht anhaltbar"
    fi
    "$PCT" unmount "$VMID" >/dev/null 2>&1 || true
    "$PCT" destroy "$VMID" >/dev/null || die "Container $VMID nicht loeschbar"
    lxc_leftovers
    say "Container $VMID geloescht"
  fi
  rm -f "$STATE"
  done_ok "Pruefumgebung beendet; die Nebenablage bleibt bis zum Aufraeumen"
}

case "$ACTION" in
  status) do_status ;;
  start) do_start ;;
  verify) do_verify ;;
  stop) do_stop ;;
  *) die "unbekannte Aktion '$ACTION'" ;;
esac
