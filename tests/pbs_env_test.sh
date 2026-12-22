#!/usr/bin/env bash
# Test der PBS-Pruefumgebung (offsite-backup/scripts/pbs_env_nas.sh) ohne Proxmox:
# pct, pvesh, pvesm, findmnt und pgrep sind Attrappen, /etc/pve ist ein
# Verzeichnis. Geprueft werden vor allem die Sicherheitsregeln: nie der echte
# Datenspeicher, nur freie VMID, nur eigene Objekte loeschen, Rueckbau bei
# gescheitertem Start.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ENGINE="${PBS_ENV_ENGINE:-$HERE/../offsite-backup/scripts/pbs_env_nas.sh}"
command -v jq >/dev/null || { echo "FAIL [setup] jq fehlt"; exit 1; }
T="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$T"' EXIT
export T
FAILS=0
ok() { echo "[OK ] $*"; }
bad() { echo "[FAIL] $*"; FAILS=$((FAILS + 1)); }
check() { local msg="$1"; shift; if "$@"; then ok "$msg"; else bad "$msg"; return 1; fi; }

FAKE="$T/fake"; mkdir -p "$FAKE"
# --- Attrappen ------------------------------------------------------------------
cat > "$FAKE/pct" <<'EOF'
#!/usr/bin/env bash
set -u
P="$T/pve"
ev() { echo "$*" >> "$T/events"; }
cf() { echo "$P/lxc/$1.conf"; }
setopt() {   # vmid key value (Hauptabschnitt)
  local f; f="$(cf "$1")"
  awk -v k="$2" -v v="$3" 'BEGIN{done=0} /^\[/{ if(!done){print k": "v; done=1} main=0 }
    !/^\[/ && index($0, k": ")==1 && !done { print k": "v; done=1; next } {print} END{ if(!done) print k": "v }' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}
delopt() { local f; f="$(cf "$1")"; awk -v k="$2" 'index($0, k": ")==1 {next} {print}' "$f" > "$f.tmp" && mv "$f.tmp" "$f"; }
cmd="$1"; shift
case "$cmd" in
  restore)
    v="$1"; d="$2"; shift 2
    [[ -e "$(cf "$v")" ]] && { echo "CT $v exists"; exit 1; }
    [[ -n "${FAIL_RESTORE:-}" ]] && { echo "restore failed"; exit 1; }
    cp "$d" "$(cf "$v")"; mkdir -p "$T/rootfs/$v"; cp -a "$T/tpl-rootfs/." "$T/rootfs/$v/"
    uniq=0
    while (($#)); do case "$1" in --storage) shift 2 ;; --unique) uniq=1; shift 2 ;; --*) setopt "$v" "${1#--}" "$2"; shift 2 ;; *) shift ;; esac; done
    (( uniq )) && sed -i 's/hwaddr=[0-9A-F:]*/hwaddr=AA:BB:CC:00:00:01/' "$(cf "$v")"
    ev "restore $v"; echo "extracting archive"; exit 0 ;;
  set)
    v="$1"; shift
    while (($#)); do
      case "$1" in
        --delete) for k in ${2//,/ }; do delopt "$v" "$k"; done; shift 2 ;;
        --*) setopt "$v" "${1#--}" "$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    ev "set $v"; exit 0 ;;
  mount)
    v="$1"; stat -c %i "$T/rootfs/$v/etc/proxmox-backup/datastore.cfg" > "$T/inode.before"
    ev "mount $v"; echo "mounted CT $v in '$T/rootfs/$v'"; exit 0 ;;
  unmount) ev "unmount $1"; exit 0 ;;
  start)
    v="$1"; f="$(cf "$v")"; mkdir -p "$T/lxcrun/$v/passthrough"; : > "$T/lxcrun/$v/rules.seccomp"
    ev "start $v lxc=$(grep -c '^lxc\.' "$f") mp=$(grep '^mp0:' "$f" | cut -d' ' -f2-) onboot=$(grep '^onboot:' "$f" | cut -d' ' -f2)"
    echo running > "$T/ct.$v"; exit 0 ;;
  stop|shutdown) echo stopped > "$T/ct.$1"; ev "$cmd $1"; exit 0 ;;
  destroy) v="$1"; rm -f "$(cf "$v")"; rm -rf "${T:?}/rootfs/$v" "$T/ct.$v"; ev "destroy $v"; exit 0 ;;
  status) [[ -f "$(cf "$1")" ]] || exit 2; echo "status: $(cat "$T/ct.$1" 2>/dev/null || echo stopped)"; exit 0 ;;
  exec)
    v="$1"; shift; [[ "$1" == -- ]] && shift
    case "$1" in
      ip) [[ -n "${NO_IP:-}" ]] || echo "2: eth0    inet ${ENV_IP:-192.0.2.33}/24 brd 192.0.2.255 scope global dynamic eth0"; exit 0 ;;
      systemctl) exit 0 ;;
      proxmox-backup-manager)
        if [[ "$2" == datastore ]]; then
          m="$(awk '$1=="maintenance-mode"{print $2}' "$T/rootfs/$v/etc/proxmox-backup/datastore.cfg")"
          jq -cn --arg m "$m" '{name:"NAS", path:"/PBS/NAS"} + (if $m=="" then {} else {"maintenance-mode":$m} end)'; exit 0
        fi
        echo "Fingerprint (sha256): $(printf 'ab:%.0s' $(seq 31))ab"; exit 0 ;;
      proxmox-backup-debug)
        shift 2; m="$1"; path="$2"; shift 2
        case "$m $path" in
          "get /admin/datastore/NAS/namespace") echo '[{"ns":""},{"ns":"NS1"}]' ;;
          "get /admin/datastore/NAS/snapshots") if [[ "$*" == *NS1* ]]; then echo "[{},{},{}]"; else echo "[]"; fi ;;
          "create /admin/datastore/NAS/verify") echo "$* " >> "$T/verify.args"; echo '"UPID:pbs:0001:verify:NAS:root@pam:"' ;;
          "get /nodes/localhost/tasks/"*) echo "{\"status\":\"$(cat "$T/vstatus" 2>/dev/null || echo running)\"}" ;;
          *) exit 1 ;;
        esac; exit 0 ;;
      sh) echo "percentage done: 42.00% (5/12 groups)"; exit 0 ;;
    esac
    exit 1 ;;
esac
exit 1
EOF
cat > "$FAKE/pvesh" <<'EOF'
#!/usr/bin/env bash
set -u
[[ -n "${FAIL_PVESH:-}" ]] && exit 1
case "$1 $2" in
  "get /cluster/resources")
    { for f in "$T/pve/lxc/"*.conf; do [[ -f "$f" ]] && basename "$f" .conf; done; cat "$T/extra_vmids" 2>/dev/null; } \
      | jq -R -s 'split("\n") | map(select(length > 0) | {vmid: tonumber, type: "lxc"})' ;;
  "get /cluster/backup") cat "$T/jobs.json" ;;
  "set /cluster/backup/"*)
    id="${2#/cluster/backup/}"; [[ "$3" == --exclude ]] || exit 1
    jq --arg id "$id" --arg ex "$4" 'map(if .id == $id then .exclude = $ex else . end)' "$T/jobs.json" > "$T/jobs.tmp" && mv "$T/jobs.tmp" "$T/jobs.json"
    echo "pvesh set $id $4" >> "$T/events" ;;
  *) exit 1 ;;
esac
EOF
cat > "$FAKE/pvesm" <<'EOF'
#!/usr/bin/env bash
set -u
S="$T/pve/storage.cfg"
cmd="$1"; shift
case "$cmd" in
  add)
    [[ -n "${FAIL_PVESM_ADD:-}" ]] && exit 1
    t="$1"; n="$2"; shift 2; a="$*"
    { printf '\n%s: %s\n' "$t" "$n"; while (($#)); do printf '\t%s %s\n' "${1#--}" "$2"; shift 2; done; } >> "$S"
    echo "pvesm add $n $a" >> "$T/events" ;;
  set)
    n="$1"; [[ "$2 $3" == "--disable 0" ]] || exit 1
    awk -v n="$n" '/^[a-z]+: /{on=($2==n)} on && $1=="disable" {next} {print}' "$S" > "$S.tmp" && mv "$S.tmp" "$S"
    echo "pvesm enable $n" >> "$T/events" ;;
  remove)
    n="$1"
    awk -v n="$n" '/^[a-z]+: /{on=($2==n)} !on {print}' "$S" > "$S.tmp" && mv "$S.tmp" "$S"
    rm -f "$T/pve/priv/storage/$n.pw"; echo "pvesm remove $n" >> "$T/events" ;;
  status)
    n="$2"; echo "Name Type Status Total Used Available %"
    if grep -q "^[a-z]*: $n\$" "$S"; then
      dis="$(awk -v n="$n" '/^[a-z]+: /{on=($2==n)} on && $1=="disable"{print $2}' "$S")"
      if [[ "$dis" != 1 && -s "$T/pve/priv/storage/$n.pw" && -z "${ST_INACTIVE:-}" ]]; then echo "$n pbs active 1 1 1 1%"; else echo "$n pbs inactive 0 0 0 N/A"; fi
    fi ;;
  *) exit 1 ;;
esac
EOF
cat > "$FAKE/findmnt" <<'EOF'
#!/usr/bin/env bash
p="${*: -1}"
best=""; bl=0
while IFS=$'\t' read -r src mp; do
  if [[ "$p" == "$mp" || "$p" == "$mp"/* ]] && (( ${#mp} > bl )); then best="$src"; bl=${#mp}; fi
done < "$T/mounts"
[[ -n "$best" ]] && echo "$best"
EOF
cat > "$FAKE/pgrep" <<'EOF'
#!/usr/bin/env bash
[[ -f "$T/restore_running" ]]
EOF
chmod +x "$FAKE"/*

RID=20261222-090000
Z="$T/zpool"
SIDE="$Z/OffsiteRestore/$RID/ZPool/PBS/NAS"
DUMP="$T/dump/vzdump-lxc-901-2026_12_21-00_00_01.tar.zst"

reset_world() {
  rm -rf "${T:?}/pve" "$T/state" "$T/rootfs" "$T/lxcrun" "$T/tpl-rootfs" "$Z" "$T/dump" "$T"/ct.* "$T/events" "$T/extra_vmids" \
         "$T/restore_running" "$T/verify.args" "$T/vstatus" "$T/inode.before"
  mkdir -p "$T/pve/lxc" "$T/pve/priv/storage" "$T/state/$RID" "$SIDE/.chunks/0000" "$Z/PBS/NAS/.chunks" "$T/dump" \
           "$T/tpl-rootfs/etc/proxmox-backup"
  : > "$T/events"
  printf 'arch: amd64\nhostname: pbs1\nnet0: name=eth0,bridge=vmbr0,gw=192.0.2.1,hwaddr=BC:24:11:00:00:01,ip=192.0.2.11/24,tag=10,type=veth\nonboot: 1\nrootfs: local-lvm:vm-901-disk-0,size=10G\nunprivileged: 1\nlxc.mount.entry: %s PBS none defaults,bind,create=file\n' \
    "$Z/PBS" > "$T/pve/lxc/901.conf"
  # Die "Sicherung" enthaelt die Konfiguration des echten PBS, inkl. Einbindung
  # des echten Datenspeichers und einer zweiten Netzwerkkarte.
  { cat "$T/pve/lxc/901.conf"; echo "net1: name=eth1,bridge=vmbr0,ip=192.0.2.19/24,type=veth"; echo "mp1: /ZPool/other,mp=/other"; } > "$DUMP"
  printf 'datastore: NAS\n\tcomment \n\tgc-schedule daily\n\tnotification-mode notification-system\n\tpath /PBS/NAS\n' \
    > "$T/tpl-rootfs/etc/proxmox-backup/datastore.cfg"
  printf 'verification: v-1\n\tschedule daily\n\tstore NAS\n' > "$T/tpl-rootfs/etc/proxmox-backup/verification.cfg"
  printf 'prune: p-1\n\tschedule daily\n\tstore NAS\n' > "$T/tpl-rootfs/etc/proxmox-backup/prune.cfg"
  printf 'dir: local\n\tpath /var/lib/vz\n\tcontent iso\n\npbs: PBS-MAIN\n\tdatastore NAS\n\tserver 192.0.2.11\n\tcontent backup\n\tfingerprint 6C:26\n\tnamespace NS1\n\tusername root@pam!tok1\n' \
    > "$T/pve/storage.cfg"
  echo "geheim" > "$T/pve/priv/storage/PBS-MAIN.pw"
  echo '[{"id":"job-901","vmid":"901"},{"id":"backup-alle-pbs","all":1,"exclude":"901"}]' > "$T/jobs.json"
  printf 'ZPool\t%s\nZPool/OffsiteRestore/%s\t%s\n' "$Z" "$RID" "$Z/OffsiteRestore/$RID" > "$T/mounts"
  jq -n --arg s "$SIDE" --arg id "$RID" --arg t "$Z/PBS/NAS" '{id:$id, items:[{dest:"ZPool/PBS/NAS", target:$t, side:$s, service:"pbs"}]}' > "$T/state/$RID/plan.json"
  : > "$T/state/$RID/side-complete"
}

run() {   # Aktion -> rc; Ausgabe in out.log
  env PATH="$FAKE:$PATH" PVE_DIR="$T/pve" PCT_BIN="$FAKE/pct" PVESH_BIN="$FAKE/pvesh" PVESM_BIN="$FAKE/pvesm" \
    FINDMNT_BIN="$FAKE/findmnt" PGREP_BIN="$FAKE/pgrep" RESTORE_STATE_ROOT="$T/state" LXC_DIR="$T/lxcrun" \
    PBS_ENV_LOCK="$T/env.lock" OFFSITE_JOB_LOCK="$T/job.lock" PBS_ENV_POLL=1 PBS_ENV_IP_WAIT=2 PBS_ENV_SVC_WAIT=2 PBS_ENV_ST_WAIT=2 \
    PBS_VMID=901 PBS_STORE=NAS PBS_ENV_ID="${E_ID:-$RID}" PBS_ENV_SIDE="${E_SIDE:-$SIDE}" PBS_ENV_DUMP="${E_DUMP:-$DUMP}" \
    PBS_ENV_ACTION="$1" bash "$ENGINE" > "$T/out.log" 2>&1
}
rc_of() { run "$@"; echo $?; }
result() { sed -n 's/^PBS_ENV_RESULT //p' "$T/out.log" | tail -n1; }
showlog() { sed 's/^/      | /' "$T/out.log" | tail -n "${1:-12}"; }
C9="$T/pve/lxc/9901.conf"
nothing_created() { [[ ! -e "$C9" ]] && ! grep -q "^pvesm add" "$T/events" && [[ ! -e "$T/state/pbs-env.json" ]] && ! grep -q "^restore" "$T/events"; }

# 1) Start
reset_world
rc=$(rc_of start)
check "start rc=0" [ "$rc" = 0 ] || showlog 25
check "Ergebnis ok mit Adresse" bash -c 'jq -e ".ok and .state.phase == \"laeuft\" and .state.ip == \"192.0.2.33\" and .state.total == 3" <<<"$1" >/dev/null' _ "$(result)"
check "keine rohen LXC-Eintraege (echter Datenspeicher nicht eingebunden)" bash -c '! grep -q "^lxc\." "$1"' _ "$C9"
check "beim Start: keine LXC-Eintraege, nur Nebenablage, kein Autostart" grep -qx "start 9901 lxc=0 mp=$SIDE,mp=/PBS/NAS onboot=0" "$T/events"
check "weitere Einbindung und Netzwerkkarte entfernt" bash -c '! grep -qE "^(mp1|net1):" "$1"' _ "$C9"
check "Netzwerk DHCP ohne Gateway, neue MAC" bash -c 'grep -qx "net0: name=eth0,bridge=vmbr0,hwaddr=AA:BB:CC:00:00:01,tag=10,type=veth,ip=dhcp" "$1"' _ "$C9"
check "Marke, Hostname, kein Autostart" bash -c 'grep -qx "tags: offsite-pruefung" "$1" && grep -qx "hostname: pbs-offsite-pruefung" "$1" && grep -qx "onboot: 0" "$1"' _ "$C9"
R9="$T/rootfs/9901/etc/proxmox-backup"
check "Datenspeicher nur lesend, ohne GC-Zeitplan, Pfad bleibt" bash -c \
  'grep -qx $'"'"'\tmaintenance-mode type=read-only'"'"' "$1/datastore.cfg" && ! grep -q gc-schedule "$1/datastore.cfg" && grep -qx $'"'"'\tpath /PBS/NAS'"'"' "$1/datastore.cfg"' _ "$R9"
check "datastore.cfg in place geschrieben (Eigentuemer bleibt)" [ "$(stat -c %i "$R9/datastore.cfg")" = "$(cat "$T/inode.before")" ]
check "Verify- und Prune-Jobs geleert" bash -c '[ ! -s "$1/verification.cfg" ] && [ ! -s "$1/prune.cfg" ]' _ "$R9"
check "Update-Meldungen abgeschaltet" [ "$(readlink "$T/rootfs/9901/etc/systemd/system/proxmox-backup-daily-update.timer")" = /dev/null ]
check "Root-Dateisystem wieder ausgehaengt vor dem Start" bash -c 'awk "/^unmount 9901/{u=NR} /^start 9901/{s=NR} END{exit !(u && s && u<s)}" "$1"' _ "$T/events"
check "VMID aus 'alle Gaeste'-Job ausgenommen, Einzeljob unveraendert" bash -c \
  'jq -e ".[0].exclude == null and .[1].exclude == \"901,9901\"" "$1" >/dev/null' _ "$T/jobs.json"
check "Ausnahme vor dem Anlegen" bash -c 'awk "/^pvesh set/{p=NR} /^restore/{r=NR} END{exit !(p && r && p<r)}" "$1"' _ "$T/events"
check "PVE-Speicher wie Vorlage (Benutzer, Namespace), neue Adresse, aktiv" bash -c \
  'awk "/^pbs: PBS-OFFSITE/{on=1} on" "$1" > "$1.n"; grep -qx $'"'"'\tserver 192.0.2.33'"'"' "$1.n" && grep -qx $'"'"'\tusername root@pam!tok1'"'"' "$1.n" && grep -qx $'"'"'\tnamespace NS1'"'"' "$1.n" && grep -qx $'"'"'\tprune-backups keep-all=1'"'"' "$1.n" && ! grep -q "disable" "$1.n"' _ "$T/pve/storage.cfg"
check "Anmeldedaten kopiert" cmp -s "$T/pve/priv/storage/PBS-MAIN.pw" "$T/pve/priv/storage/PBS-OFFSITE.pw"
check "erst deaktiviert angelegt, dann Anmeldedaten, dann aktiviert" bash -c \
  'grep -q "^pvesm add PBS-OFFSITE .*--disable 1" "$1" && awk "/^pvesm add/{a=NR} /^pvesm enable/{e=NR} END{exit !(a && e && a<e)}" "$1"' _ "$T/events"
check "Vorlage unveraendert" bash -c 'awk "/^pbs: PBS-MAIN/{on=1} /^$/{on=0} on" "$1" | grep -qx $'"'"'\tserver 192.0.2.11'"'"'' _ "$T/pve/storage.cfg"

# 2) Status, Pruefung
rc=$(rc_of status)
check "status: Container laeuft, Speicher aktiv" bash -c '[ "$1" = 0 ] && jq -e ".ct == \"running\" and .storage == \"active\"" <<<"$2" >/dev/null' _ "$rc" "$(result)"
rc=$(rc_of verify)
check "verify gestartet, UPID vermerkt" bash -c '[ "$1" = 0 ] && jq -e ".state.verify_upid | startswith(\"UPID:\")" <<<"$2" >/dev/null' _ "$rc" "$(result)"
check "verify liest wirklich (--ignore-verified false)" grep -q -- "--ignore-verified false" "$T/verify.args"
rc=$(rc_of verify)
check "zweite Pruefung waehrend der ersten verweigert" [ "$rc" = 2 ]
rc=$(rc_of status)
check "status zeigt Pruefung und Fortschritt" bash -c 'jq -e ".verify.status == \"running\" and (.verify_tail | test(\"42\"))" <<<"$1" >/dev/null' _ "$(result)"
rc=$(rc_of start)
check "zweiter Start verweigert, nichts angelegt" bash -c '[ "$1" = 2 ] && [ "$(grep -c "^restore" "$2")" = 1 ]' _ "$rc" "$T/events"

# 3) Beenden
rc=$(rc_of stop)
check "stop rc=0" [ "$rc" = 0 ] || showlog
check "Speicher, Anmeldedaten, Container, Zustand weg" bash -c \
  '! grep -q PBS-OFFSITE "$1/storage.cfg" && [ ! -e "$1/priv/storage/PBS-OFFSITE.pw" ] && [ ! -e "$1/lxc/9901.conf" ] && [ ! -e "$2/pbs-env.json" ]' _ "$T/pve" "$T/state"
check "Vorlage und echter PBS unberuehrt" bash -c 'grep -q "^pbs: PBS-MAIN" "$1/storage.cfg" && [ -s "$1/priv/storage/PBS-MAIN.pw" ] && grep -q "^lxc.mount.entry" "$1/lxc/901.conf"' _ "$T/pve"
check "Nebenablage bleibt" [ -d "$SIDE/.chunks" ]
check "LXC-Laufzeitreste des Containers entfernt" [ ! -e "$T/lxcrun/9901" ]
rc=$(rc_of stop)
check "stop ein zweites Mal: rc=0" [ "$rc" = 0 ]

# 4) Verweigerungen vor jeder Aenderung
refuse() {   # Beschreibung Vorbereitung
  local msg="$1" prep="$2"
  reset_world; eval "$prep"
  local rc; rc=$(rc_of start)
  check "verweigert: $msg" bash -c '[ "$1" = 2 ] && jq -e ".ok == false" <<<"$2" >/dev/null' _ "$rc" "$(result)" || showlog 6
  check "  ... nichts angelegt" nothing_created
}
refuse "Nebenablage unvollstaendig" 'rm -f "$T/state/$RID/side-complete"'
refuse "Nebenablage nicht auf dem Nebenablage-Dataset" 'printf "ZPool\t%s\n" "$Z" > "$T/mounts"'
refuse "Verknuepfung im Pfad" 'mv "$SIDE" "$SIDE.real"; ln -s "$SIDE.real" "$SIDE"'
refuse "kein PBS-Datenspeicher (.chunks fehlt)" 'rm -rf "$SIDE/.chunks"'
refuse "Pfad nicht im Plan der Rueckholung" 'jq ".items[0].side = \"/x/y\"" "$T/state/$RID/plan.json" > "$T/p" && mv "$T/p" "$T/state/$RID/plan.json"'
refuse "VMID im Cluster vergeben" 'echo 9901 > "$T/extra_vmids"'
refuse "VMID-Pruefung nicht moeglich" 'export FAIL_PVESH=1'; unset FAIL_PVESH
refuse "PVE-Speicher PBS-OFFSITE gibt es schon" 'printf "\npbs: PBS-OFFSITE\n\tdatastore X\n" >> "$T/pve/storage.cfg"'
run stop
check "  ... fremder Speicher bleibt auch nach stop" grep -q "^pbs: PBS-OFFSITE" "$T/pve/storage.cfg"
refuse "Rueckholung laeuft" ': > "$T/restore_running"'
refuse "Nebenablage ueberschneidet Einbindung des PBS" 'sed -i "s#^lxc.mount.entry: [^ ]*#lxc.mount.entry: $Z/OffsiteRestore#" "$T/pve/lxc/901.conf"'
refuse "vzdump eines anderen Gasts" 'cp "$DUMP" "$T/dump/vzdump-lxc-902-2026_12_21-00_00_01.tar.zst"; export E_DUMP="$T/dump/vzdump-lxc-902-2026_12_21-00_00_01.tar.zst"'; unset E_DUMP
refuse "Vorlage nicht eindeutig" 'printf "\npbs: PBS-ZWEI\n\tdatastore NAS\n\tusername x@pbs\n" >> "$T/pve/storage.cfg"'
refuse "ungueltige Rueckhol-ID" 'export E_ID="../x"'; unset E_ID

# 4b) Quelle enthaelt den Datenspeicher (dest ZPool/PBS, Datenspeicher unter NAS,
#     wie in der mitgelieferten Konfiguration, Codex-Befund zu #25)
reset_world
OUTER="$Z/OffsiteRestore/$RID/ZPool/PBS"
jq -n --arg s "$OUTER" --arg id "$RID" --arg t "$Z/PBS" '{id:$id, items:[{dest:"ZPool/PBS", target:$t, side:$s, service:"pbs"}]}' > "$T/state/$RID/plan.json"
mkdir -p "$OUTER/anderes"
rc=$(export E_SIDE="$OUTER"; rc_of start)
check "Quelle mit Datenspeicher darin: rc=0" [ "$rc" = 0 ] || showlog 12
check "  ... eingebunden wird genau der Datenspeicher (NAS)" grep -qx "mp0: $SIDE,mp=/PBS/NAS" "$C9"
check "  ... Zustand: Quelle und Datenspeicher vermerkt" bash -c 'jq -e --arg o "$2" --arg s "$3" ".state.side == \$o and .state.dsside == \$s" <<<"$1" >/dev/null' _ "$(result)" "$OUTER" "$SIDE"
run stop
# Datenspeicher laut Sicherung (NAS) fehlt in der Nebenablage, ein anderer ist da
reset_world
jq -n --arg s "$OUTER" --arg id "$RID" --arg t "$Z/PBS" '{id:$id, items:[{dest:"ZPool/PBS", target:$t, side:$s, service:"pbs"}]}' > "$T/state/$RID/plan.json"
mv "$SIDE" "$OUTER/ANDERER"
rc=$(export E_SIDE="$OUTER"; rc_of start)
check "falscher Datenspeicher in der Nebenablage: rc=2, zurueckgebaut" bash -c \
  '[ "$1" = 2 ] && grep -q "liegt nicht in der Nebenablage" "$2" && [ ! -e "$3" ] && [ ! -e "$4/pbs-env.json" ]' _ "$rc" "$T/out.log" "$C9" "$T/state"

# 5) Fremder Container auf der VMID: nie loeschen
reset_world
printf 'hostname: fremd\nonboot: 1\n' > "$C9"
mkdir -p "$T/lxcrun/9901/passthrough"
rc=$(rc_of stop)
check "stop mit fremdem Container 9901: verweigert, bleibt" bash -c '[ "$1" = 2 ] && grep -q "hostname: fremd" "$2"' _ "$rc" "$C9"
check "  ... auch seine LXC-Laufzeitdateien bleiben" [ -d "$T/lxcrun/9901/passthrough" ]

# 6) Rueckbau bei gescheitertem Start
reset_world
rc=$(export NO_IP=1; rc_of start)
check "ohne DHCP-Adresse: rc=2" [ "$rc" = 2 ]
check "  ... Container geloescht, Zustand weg" bash -c '[ ! -e "$1" ] && [ ! -e "$2/pbs-env.json" ] && grep -q "^destroy 9901" "$3"' _ "$C9" "$T/state" "$T/events"
reset_world
rc=$(export ST_INACTIVE=1; rc_of start)
check "PVE-Speicher wird nicht aktiv: rc=2" [ "$rc" = 2 ]
check "  ... LXC-Laufzeitreste auch beim Rueckbau entfernt" [ ! -e "$T/lxcrun/9901" ]
check "  ... Speicher, Anmeldedaten und Container entfernt" bash -c \
  '! grep -q PBS-OFFSITE "$1/storage.cfg" && [ ! -e "$1/priv/storage/PBS-OFFSITE.pw" ] && [ ! -e "$1/lxc/9901.conf" ] && [ ! -e "$2/pbs-env.json" ]' _ "$T/pve" "$T/state"
reset_world
rc=$(export FAIL_RESTORE=1; rc_of start)
check "pct restore scheitert: rc=2, Zustand weg" bash -c '[ "$1" = 2 ] && [ ! -e "$2/pbs-env.json" ] && [ ! -e "$3" ]' _ "$rc" "$T/state" "$C9"
reset_world
rc=$(export ENV_IP=192.0.2.11; rc_of start)
check "Adresse = echter PBS: rc=2, zurueckgebaut" bash -c '[ "$1" = 2 ] && [ ! -e "$2" ]' _ "$rc" "$C9"

echo
if (( FAILS > 0 )); then echo "$FAILS Fehler"; exit 1; fi
echo "Alle Pruefungen bestanden"
