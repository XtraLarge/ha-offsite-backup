#!/usr/bin/env bash
# Läuft auf der NAS via SSH-Pipe. Alle konfigurierbaren Werte kommen per
# Umgebungsvariable vom HA-Add-on (backup.sh). Defaults sichern Standalone-Betrieb.
set -euo pipefail

SNAPSHOT_PREFIX="${SNAPSHOT_PREFIX:-pre_rsync}"
OFFSITE_USER="${OFFSITE_USER:?Offsite-User nicht gesetzt – wird von backup.sh übergeben}"
OFFSITE_HOST="${OFFSITE_HOST:?Offsite-Host nicht gesetzt – wird von backup.sh übergeben}"
OFFSITE_PATH="${OFFSITE_PATH:-/home}"
OFFSITE_PORT="${OFFSITE_PORT:-23}"
OFFSITE_BOX_ID="${OFFSITE_BOX_ID:?Offsite-Box-ID nicht gesetzt – wird von backup.sh übergeben}"
OFFSITE_SNAPSHOT_KEEP="${OFFSITE_SNAPSHOT_KEEP:-20}"
VZDUMP_KEEP="${VZDUMP_KEEP:-10}"

# Rueckgabekanal von hetzner_api(). Vorinitialisiert, damit ein Lesezugriff
# unter "set -u" auch dann nicht abbricht, wenn die Funktion nie lief.
HTTP_CODE="000"
HTTP_BODY=""

# Voruebergehende Fehler der Hetzner-API (keine Antwort, 429, 5xx) werden
# wiederholt, statt den Lauf sofort abzubrechen (Vorfall 2026-12-09: ein
# einzelnes HTTP 500 im Token-Check kostete das komplette Wochen-Backup).
HETZNER_API_RETRIES="${HETZNER_API_RETRIES:-5}"
HETZNER_API_RETRY_SLEEP="${HETZNER_API_RETRY_SLEEP:-60}"
[[ "$HETZNER_API_RETRIES" =~ ^[1-9][0-9]*$ ]] || HETZNER_API_RETRIES=5
[[ "$HETZNER_API_RETRY_SLEEP" =~ ^[0-9]+$ ]] || HETZNER_API_RETRY_SLEEP=60

# Liefert 0, wenn der HTTP-Status ein voruebergehender Fehler ist.
is_transient_http() {
  [[ "$1" == "000" || "$1" == "429" || "$1" =~ ^5[0-9][0-9]$ ]]
}

# --- BackupPC-Sperre ----------------------------------------------------------
# Kein Offsite-Lauf parallel zu BackupPC. Ein Snapshot mitten im
# BackupPC_nightly ist nur crash-konsistent (Referenzzaehler/Pool halb
# aktualisiert, vor einer Wiederherstellung waere BackupPC_fsck noetig), und
# die Doppellast bremst beide Seiten massiv aus (Vorfall 2026-12-09/10:
# Nightly 7 h 50 min statt 1,5-3 h, 45 statt 1 refCount-Fehler).
# BackupPC-Prozesse sind auf dem ZFS-Host auch dann sichtbar, wenn BackupPC in
# einem Container (LXC/Docker) laeuft. Laeuft BackupPC woanders, findet die
# Pruefung nichts und blockiert nichts.
BACKUPPC_GUARD="${BACKUPPC_GUARD:-1}"
BACKUPPC_GUARD_WAIT="${BACKUPPC_GUARD_WAIT:-3600}"
BACKUPPC_GUARD_POLL="${BACKUPPC_GUARD_POLL:-60}"
[[ "$BACKUPPC_GUARD_WAIT" =~ ^[0-9]+$ ]] || BACKUPPC_GUARD_WAIT=3600
[[ "$BACKUPPC_GUARD_POLL" =~ ^[1-9][0-9]*$ ]] || BACKUPPC_GUARD_POLL=60
# Der Waechter in api.py haelt einen Lauf fuer haengend, wenn run.log laenger
# als STALL_SECS (1800 s) still ist, und beendet ihn. Deshalb schreibt die
# Sperre bei JEDER Pruefung eine Zeile, und das Intervall ist hart begrenzt.
(( BACKUPPC_GUARD_POLL <= 600 )) || BACKUPPC_GUARD_POLL=600
BACKUPPC_BUSY_RE='BackupPC_(dump|nightly|refCountUpdate|restore|archive)([[:space:]]|$)|rsync_bpc([[:space:]]|$)'
# Eigener Exit-Code: api.py meldet ihn als "nicht gestartet", nicht als
# Transferfehler (EX_TEMPFAIL).
EXIT_BACKUPPC_BUSY=75

# Gibt die aktiven BackupPC-Prozesse aus (leer = ruhig). Kein frueh
# abbrechender Pipe-Leser (pipefail, siehe tests/pipefail_sigpipe_test.sh).
backuppc_busy_list() {
  pgrep -af -- "$BACKUPPC_BUSY_RE" 2>/dev/null || true
}

# Wartet bis zu BACKUPPC_GUARD_WAIT Sekunden, bis BackupPC ruhig ist.
# Rueckgabe 0 = ruhig (Lauf darf starten), 1 = weiterhin aktiv.
wait_for_backuppc_idle() {
  if [[ "$BACKUPPC_GUARD" != "1" ]]; then
    echo "$(date '+%F %T'): BackupPC-Sperre deaktiviert (BACKUPPC_GUARD=$BACKUPPC_GUARD)"
    return 0
  fi
  local waited=0 busy
  while :; do
    busy="$(backuppc_busy_list)"
    if [[ -z "$busy" ]]; then
      echo "$(date '+%F %T'): BackupPC-Sperre: BackupPC ruhig (gewartet ${waited}s)"
      return 0
    fi
    if (( waited >= BACKUPPC_GUARD_WAIT )); then
      echo "$(date '+%F %T'): ABBRUCH: BackupPC nach ${waited}s weiterhin aktiv - kein Offsite-Lauf parallel zu BackupPC. Aktive Prozesse:"
      printf '%s\n' "$busy" | cut -c1-160 | sed 's/^/  /'
      return 1
    fi
    if (( waited == 0 )); then
      echo "$(date '+%F %T'): BackupPC aktiv - warte bis zu ${BACKUPPC_GUARD_WAIT}s. Aktive Prozesse:"
      printf '%s\n' "$busy" | cut -c1-160 | sed 's/^/  /'
    else
      # Lebenszeichen fuer den Haenger-Waechter (run.log darf nicht still sein).
      echo "$(date '+%F %T'): BackupPC-Sperre: BackupPC weiter aktiv ($(grep -c . <<<"$busy") Prozesse), gewartet ${waited}s von ${BACKUPPC_GUARD_WAIT}s"
    fi
    sleep "$BACKUPPC_GUARD_POLL"
    waited=$(( waited + BACKUPPC_GUARD_POLL ))
  done
}
USE_SSH_PASSWORD="${USE_SSH_PASSWORD:-0}"
STATUS_INTERVAL=60
RSYNC_MAX_RETRIES=5
RSYNC_RETRY_SLEEP=120
RSYNC_RETRY_BACKOFF=1
RSYNC_IO_TIMEOUT=600
SSH_CONNECT_TIMEOUT=30
# Liste der geaenderten Dateien je Lauf (rsync --log-file, fuer Diagnosen wie
# den CoW-Churn #747/#748). Bis 1.21.1 lag sie in /tmp – auf dem NAS ein tmpfs,
# also RAM: ein Lauf mit vielen Aenderungen belegte bis 1,5 GB bis zum naechsten
# Lauf. Jetzt auf der Platte, nach dem Lauf komprimiert, nach RSYNC_LOG_DAYS
# Tagen geloescht. Jede Etappe schreibt eine eigene Datei.
RSYNC_LOG_DIR="${RSYNC_LOG_DIR:-/var/log/offsite-backup}"
RSYNC_LOG_OLD="${RSYNC_LOG_OLD:-/tmp/rsync_itemized.log}"
RSYNC_LOG_DAYS="${RSYNC_LOG_DAYS:-35}"
[[ "$RSYNC_LOG_DAYS" =~ ^[1-9][0-9]*$ ]] || RSYNC_LOG_DAYS=35
RSYNC_LOG="${RSYNC_LOG:-$RSYNC_LOG_DIR/rsync_itemized_$(date +%Y%m%d-%H%M%S).log}"
SCREEN_LOG="${SCREEN_LOG:-/tmp/rsync_screen.log}"

is_root() { [[ "${EUID:-$(id -u)}" -eq 0 ]]; }
run_root() { if is_root; then "$@"; else sudo "$@"; fi; }

# Reste frueherer Laeufe: alten RAM-Ort raeumen, unkomprimierte Dateien
# abgebrochener Etappen komprimieren, alte Listen loeschen. Fehler hier duerfen
# den Lauf nie verhindern.
rsync_log_prepare() {
  local f
  run_root mkdir -p "$RSYNC_LOG_DIR" || return 0
  run_root rm -f -- "$RSYNC_LOG_OLD" || true
  for f in "$RSYNC_LOG_DIR"/rsync_itemized_*.log; do
    [[ -f "$f" && "$f" != "$RSYNC_LOG" ]] || continue
    run_root nice -n 19 gzip -f -- "$f" || true
  done
  run_root find "$RSYNC_LOG_DIR" -maxdepth 1 -type f -name 'rsync_itemized_*.log.gz' -mtime +"$RSYNC_LOG_DAYS" -delete || true
}
# Nach dem Lauf (auch nach einem Fehler) komprimieren; leer = entfernen.
rsync_log_finish() {
  if [[ -s "$RSYNC_LOG" ]]; then
    run_root nice -n 19 gzip -f -- "$RSYNC_LOG" 2>/dev/null || true
  elif [[ -f "$RSYNC_LOG" ]]; then
    run_root rm -f -- "$RSYNC_LOG" || true
  fi
}
rsync_log_open() {
  if ! run_root touch "$RSYNC_LOG" 2>/dev/null; then
    echo "$(date '+%F %T'): WARN: rsync-Dateiliste $RSYNC_LOG nicht anlegbar – Lauf ohne Liste"
    RSYNC_LOG=/dev/null
  fi
}
rsync_log_prepare
rsync_log_open
trap rsync_log_finish EXIT
# --mkpath (rsync >=3.2.3): legt fehlende Eltern-Pfadkomponenten des Ziels an.
# Noetig fuer verschachtelte neue dests (z. B. ZPool/VMGuest, ZPool/PBS/NAS aus
# #1054), deren Remote-Parent auf der Box noch nicht existiert; sonst scheitert
# rsync mit mkdir ... failed: No such file or directory (code 11).
RSYNC_OPTS=(
  -aHAX -W --numeric-ids --mkpath --delete-delay --max-alloc=4G
  --timeout="$RSYNC_IO_TIMEOUT" --info=none --stats
  --log-file="$RSYNC_LOG" --log-file-format="%t %o %i %n%L"
)
RSYNC_PARALLEL_JOBS="${RSYNC_PARALLEL_JOBS:-6}"
[[ "$RSYNC_PARALLEL_JOBS" =~ ^[1-9][0-9]*$ ]] || RSYNC_PARALLEL_JOBS=6
# Niedrige Prioritaet (Option rsync_low_priority, Standard an): nice fuer die
# CPU (Verschluesselung/Checksummen), ionice Klasse idle fuer die Platten.
# ZFS beachtet ionice nur eingeschraenkt; der wirksamere Hebel bei IO-Last
# ist rsync_parallel_jobs.
RSYNC_PRIO=()
if [[ "${RSYNC_LOW_PRIORITY:-true}" == "true" ]]; then
  command -v nice >/dev/null 2>&1 && RSYNC_PRIO+=(nice -n 19)
  command -v ionice >/dev/null 2>&1 && RSYNC_PRIO+=(ionice -c 3)
fi

SSH_CTL="/tmp/ctl-rsync-offline-%C"
SSH_CMD="ssh -p $OFFSITE_PORT -T -o Compression=no -c aes128-gcm@openssh.com \
  -o ConnectTimeout=$SSH_CONNECT_TIMEOUT \
  -o ServerAliveInterval=60 -o ServerAliveCountMax=10 \
  -o ControlMaster=auto -o ControlPersist=15m -o ControlPath=$SSH_CTL"

# Eigene SSH-Verbindung pro Parallel-Shard (kein gemeinsamer Master): jede
# Verbindung bekommt ihr eigenes TCP-/Congestion-Window und eine eigene CPU für
# die Verschlüsselung – das erhöht den aggregierten Durchsatz bei vielen Streams.
SSH_CMD_NOCTL="ssh -p $OFFSITE_PORT -T -o Compression=no -c aes128-gcm@openssh.com \
  -o ConnectTimeout=$SSH_CONNECT_TIMEOUT \
  -o ServerAliveInterval=60 -o ServerAliveCountMax=10"

reset_ssh_master() {
  ssh -p "$OFFSITE_PORT" -o ControlPath="$SSH_CTL" -O exit "$OFFSITE_USER@$OFFSITE_HOST" >/dev/null 2>&1 || true
}

ensure_packages() {
  local pkgs=(rsync openssh-client curl ca-certificates jq zfsutils-linux)
  local missing=()
  for p in "${pkgs[@]}"; do dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p"); done
  if [[ "${#missing[@]}" -gt 0 ]]; then
    echo "Installiere fehlende Pakete: ${missing[*]}"
    run_root env DEBIAN_FRONTEND=noninteractive apt-get update -y
    run_root env DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}"
  fi
}

check_offsite_token() {
  local token="$1" box_id="$2"
  local out http attempt=1
  while :; do
    out="$(curl -sS -H "Authorization: Bearer $token" \
          "https://api.hetzner.com/v1/storage_boxes/${box_id}" \
          -w $'\n%{http_code}' || true)"
    http="${out##*$'\n'}"
    [[ "$http" =~ ^[0-9]{3}$ ]] || http="000"
    if is_transient_http "$http" && (( attempt < HETZNER_API_RETRIES )); then
      echo "WARN: Token-Check HTTP $http (Versuch $attempt/$HETZNER_API_RETRIES) - neuer Versuch in ${HETZNER_API_RETRY_SLEEP}s"
      sleep "$HETZNER_API_RETRY_SLEEP"
      attempt=$(( attempt + 1 ))
      continue
    fi
    break
  done
  case "$http" in
    200) echo "Offsite Token-Check: OK"; return 0 ;;
    401|403) echo "FEHLER: Offsite API Token ungültig (HTTP $http)"; return 1 ;;
    404) echo "FEHLER: Storage Box ID $box_id nicht gefunden"; return 1 ;;
    *) echo "FEHLER: Token-Check HTTP $http (nach $attempt Versuchen)"; return 1 ;;
  esac
}

# Gemeinsame Sperre mit der Rueckholung (restore_nas.sh): Backup und
# Rueckholung laufen nie gleichzeitig, und solange eine Rueckholung an den
# Originalort unvollstaendig ist (backup-blocked), spiegelt kein Lauf den halben
# Stand zur Storage Box. Die Sperre gilt fuer die ganze Laufzeit (Kindprozesse
# erben sie); die Start-Skripte nehmen sie ebenfalls (Codex-Befund zu #22).
EXIT_RESTORE_BUSY=76
OFFSITE_JOB_LOCK="${OFFSITE_JOB_LOCK:-/run/lock/offsite-job.lock}"
exec 8>"$OFFSITE_JOB_LOCK"
if ! flock -w "${OFFSITE_JOB_LOCK_WAIT:-120}" 8; then
  echo "$(date '+%F %T'): ABBRUCH: eine Rueckholung (Offsite zurueckholen) laeuft – kein Offsite-Lauf"
  exit "$EXIT_RESTORE_BUSY"
fi
if [[ -f "${RESTORE_BLOCK_FILE:-/var/lib/offsite-restore/backup-blocked}" ]]; then
  echo "$(date '+%F %T'): ABBRUCH: eine Rueckholung an den Originalort ist unvollstaendig (Backup-Sperre) – kein Offsite-Lauf"
  exit "$EXIT_RESTORE_BUSY"
fi

# Auth (ssh-agent + OFFSITE_API_TOKEN) wird vom nas_bootstrap.sh in der
# screen-Session bereitgestellt und an diesen Prozess vererbt. Hier nur prüfen.
ensure_packages

if [[ -z "${OFFSITE_API_TOKEN:-}" ]]; then
  echo "FEHLER: OFFSITE_API_TOKEN nicht gesetzt"; exit 1
fi
check_offsite_token "$OFFSITE_API_TOKEN" "$OFFSITE_BOX_ID"

OFFSITE_TOKEN_LOCAL="${OFFSITE_API_TOKEN:-}"
unset OFFSITE_API_TOKEN
readonly OFFSITE_TOKEN_LOCAL

if [[ -z "$OFFSITE_TOKEN_LOCAL" ]]; then
  echo "FEHLER: Offsite Token fehlt"; exit 1
fi

# Erst starten, wenn BackupPC ruhig ist (siehe BackupPC-Sperre oben).
if ! wait_for_backuppc_idle; then
  exit "$EXIT_BACKUPPC_BUSY"
fi

run_rsync() {
  local src="$1" dst="$2"
  # --delete* greift nur bei Verzeichnis-Transfers. Bei einer Einzeldatei-Quelle
  # (z. B. ssh_config) entfernen, sonst warnt/irrt rsync.
  local RSYNC_OPTS_EFF=("${RSYNC_OPTS[@]}")
  if [[ "$src" != */ && -f "$src" ]]; then
    RSYNC_OPTS_EFF=(); local _o
    for _o in "${RSYNC_OPTS[@]}"; do [[ "$_o" == --delete* ]] && continue; RSYNC_OPTS_EFF+=("$_o"); done
  fi
  # Optionale Zusatz-Optionen (z. B. --chmod=Fo-x fuer den BackupPC-Pool, siehe
  # run_rsync_parallel): global gesetzt vom Aufrufer, sonst leer.
  if [[ -n "${RSYNC_EXTRA_OPTS+x}" && "${#RSYNC_EXTRA_OPTS[@]}" -gt 0 ]]; then
    RSYNC_OPTS_EFF+=("${RSYNC_EXTRA_OPTS[@]}")
  fi
  local retryable_codes=(10 11 12 30 35 255)
  local attempt=1 max_attempts=$((RSYNC_MAX_RETRIES + 1)) sleep_s="$RSYNC_RETRY_SLEEP"

  while (( attempt <= max_attempts )); do
    echo "$(date '+%F %T'): rsync ${attempt}/${max_attempts}: $src → $dst"
    (while true; do echo "$(date '+%F %T'): läuft: $src"; sleep "$STATUS_INTERVAL"; done) &
    local status_pid=$!
    set +e
    run_root ${RSYNC_PRIO[@]+"${RSYNC_PRIO[@]}"} rsync "${RSYNC_OPTS_EFF[@]}" -e "${RSYNC_SSH:-$SSH_CMD}" "$src" "$dst"
    local rc=$?
    set -e
    kill "$status_pid" >/dev/null 2>&1 || true
    wait "$status_pid" >/dev/null 2>&1 || true

    if [[ "$rc" -eq 0 || "$rc" -eq 23 || "$rc" -eq 24 ]]; then return 0; fi

    local is_retryable=0
    for c in "${retryable_codes[@]}"; do [[ "$rc" -eq "$c" ]] && is_retryable=1; done

    if (( is_retryable == 1 )) && (( attempt < max_attempts )); then
      echo "$(date '+%F %T'): rsync Fehler rc=$rc – Retry in ${sleep_s}s"
      reset_ssh_master; sleep "$sleep_s"
      [[ "$RSYNC_RETRY_BACKOFF" -gt 1 ]] && sleep_s=$(( sleep_s * RSYNC_RETRY_BACKOFF ))
      ((attempt++)); continue
    fi
    echo "$(date '+%F %T'): rsync endgültig fehlgeschlagen rc=$rc"
    return "$rc"
  done
}

# Großen Baum (BackupPC-Pool) parallel übertragen. Aufteilung in Shards =
# Verzeichnisse auf Tiefe 2 (z. B. pc/<host>, cpool/<hex>). Bei BackupPC v4 ist
# der Pool inhaltsadressiert (jede Datei liegt an genau einem Pfad, kein
# Hardlink zwischen Pool-Dateien) und pc/-Bäume referenzieren den Pool über
# Digests in attrib-Dateien statt über FS-Hardlinks – daher ist Sharding
# verlustfrei: jede Datei landet in genau einem Shard, --delete je Shard ist
# korrekt, und es brechen keine für die Wiederherstellung nötigen Hardlinks.
# $1 = lokaler Quell-Root (mit/ohne /), $2 = entfernter Zielpfad (ohne user@host)
run_rsync_parallel() {
  local src_root="${1%/}" dst_path="${2%/}"
  local jobs="$RSYNC_PARALLEL_JOBS"
  local remote="${OFFSITE_USER}@${OFFSITE_HOST}"

  echo "$(date '+%F %T'): Parallel-Sync (${jobs} Streams): $src_root → ${remote}:${dst_path}/"

  # HAERTUNG (Wissen #747/#748): Der BackupPC-4-Pool markiert Loeschkandidaten
  # transient ueber das other-execute-Bit (S_IXOTH -> Mode 0445 „pending delete").
  # Dieses Bit wechselt im Normalbetrieb staendig. Mit -p+-W wuerde jeder Wechsel
  # einen Perm-Diff und damit CoW-Churn auf der Hetzner-Box erzeugen (bis hin zum
  # Box-Ueberlauf). --chmod=Fo-x maskiert NUR dieses Bit fuer Dateien: die
  # Offsite-Kopie bekommt immer den kanonischen Pool-Mode 0444. Der Inhalt bleibt
  # unveraendert; BackupPC leitet die pending-delete-Marker beim naechsten Lauf
  # ohnehin selbst wieder ab. Gilt bewusst NUR fuer den Pool-Pfad (nicht global),
  # damit die Modes der uebrigen Quellen 1:1 erhalten bleiben.
  # Seit 1.20 laeuft auch der PBS-Datenspeicher parallel: die Haertung gilt nur
  # fuer einen BackupPC-Datenbaum (cpool/ und pc/ in der Wurzel), damit andere
  # Quellen ihre Modes 1:1 behalten.
  local RSYNC_EXTRA_OPTS=() chm=()
  if run_root test -d "$src_root/cpool" && run_root test -d "$src_root/pc"; then
    RSYNC_EXTRA_OPTS=(--chmod=Fo-x); chm=(--chmod=Fo-x)
    echo "$(date '+%F %T'): BackupPC-Pool erkannt: --chmod=Fo-x (Löschmarker maskiert)"
  fi

  # Struktur-Pass: alles bis Tiefe 2 (Top-Level-Dateien + leere Shard-Dirs),
  # Inhalte ab Tiefe 3 ausgeschlossen (übernehmen die Shards). --delete entfernt
  # hier verwaiste Top-Level-Einträge; ausgeschlossene (= Shard-)Inhalte sind
  # vor Löschung geschützt.
  echo "$(date '+%F %T'): Struktur-Pass (Tiefe ≤2) …"
  local skel_opts=(
    -aHAX -W --numeric-ids --mkpath --max-alloc=4G ${chm[@]+"${chm[@]}"}
    --timeout="$RSYNC_IO_TIMEOUT" --info=none --stats
    --delete -f '- /*/*/**'
  )
  run_root rsync "${skel_opts[@]}" -e "$SSH_CMD" "$src_root/" "${remote}:${dst_path}/"

  local shards=()
  mapfile -t shards < <(run_root find "$src_root" -mindepth 2 -maxdepth 2 -type d -printf '%P\n' 2>/dev/null | LC_ALL=C sort | group_shards)
  local total="${#shards[@]}" groups=0 shard
  for shard in ${shards[@]+"${shards[@]}"}; do [[ "$shard" == *//* ]] && groups=$(( groups + 1 )); done
  if (( groups > 0 )); then
    echo "$(date '+%F %T'): $total Shards zu übertragen ($groups davon gruppiert)"
  else
    echo "$(date '+%F %T'): $total Shards zu übertragen"
  fi
  if [[ "$total" -eq 0 ]]; then
    echo "$(date '+%F %T'): Keine Tiefe-2-Verzeichnisse – Struktur-Pass deckt alles ab."
    return 0
  fi

  local rc_dir; rc_dir="$(mktemp -d)"
  for shard in "${shards[@]}"; do
    # Fortsetzung: in einer frueheren Etappe auf demselben Snapshot fertig
    # gewordene Teile nicht erneut abgleichen (Zeile zaehlt fuer den Fortschritt).
    if [[ -n "${RESUME_SRC_KEY:-}" ]] && resume_is_done "shard:$RESUME_SRC_KEY" "$shard"; then
      echo "$(date '+%F %T'): Shard fertig: $shard (aus früherer Etappe)"
      continue
    fi
    while (( $(jobs -rp | wc -l) >= jobs )); do wait -n 2>/dev/null || wait; done
    (
      s_src="$src_root/$shard/"; s_dst="${remote}:${dst_path}/$shard/"; s_lbl="$shard"
      if [[ "$shard" == *//* ]]; then
        # Gruppen-Teil: a/ nach a/, nur die Verzeichnisse a/c* (shard_filters)
        g_a="${shard%%//*}"; g_c="${shard#*//}"
        s_src="$src_root/$g_a/"; s_dst="${remote}:${dst_path}/$g_a/"; s_lbl="$g_a/$g_c*"
        mapfile -t g_f < <(shard_filters "$g_c")
        RSYNC_EXTRA_OPTS+=("${g_f[@]}")
      fi
      if RSYNC_SSH="$SSH_CMD_NOCTL" run_rsync "$s_src" "$s_dst"; then
        echo "$(date '+%F %T'): Shard fertig: $s_lbl"
        if [[ -n "${RESUME_SRC_KEY:-}" ]]; then
          resume_mark_done "shard:$RESUME_SRC_KEY" "$shard"
        fi
      else
        : > "$rc_dir/fail.$BASHPID"
      fi
    ) &
  done
  wait

  local fails; fails="$(find "$rc_dir" -type f -name 'fail.*' 2>/dev/null | wc -l)"
  rm -rf "$rc_dir"
  if (( fails > 0 )); then
    echo "$(date '+%F %T'): FEHLER: $fails von $total Shards fehlgeschlagen"
    return 1
  fi
  echo "$(date '+%F %T'): Alle $total Shards erfolgreich übertragen"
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

zfs_destroy_retry() {
  local snap="$1" i
  for i in 1 2 3; do
    if run_root zfs destroy "$snap" 2>/dev/null; then
      echo "$(date '+%F %T'): Snapshot gelöscht: $snap"
      return 0
    fi
    echo "$(date '+%F %T'): Snapshot busy, Versuch $i/3 – warte 30s: $snap"
    sleep 30
  done
  echo "$(date '+%F %T'): Snapshot noch busy – deferred destroy: $snap"
  run_root zfs destroy -d "$snap"
}

# --- Fortsetzung auf demselben Snapshot -----------------------------------------
# Wird ein Lauf pausiert (Etappen-Modus, BackupPC aktiv) oder stuerzt er ab,
# bleiben der ZFS-Snapshot und eine Merkliste der fertigen Teile auf der NAS.
# Die naechste Etappe arbeitet auf DEMSELBEN Snapshot weiter und uebertraegt nur
# noch die offenen Teile. Fertige Teile sind sicher aktuell: ihre Quelle (der
# Snapshot) aendert sich nicht, und auf der Box schreibt nur dieser Lauf.
# Ergebnis: ein einheitlicher Stand ueber alle Etappen, ohne Vergleich von vorn.
# Verworfen wird der Stand, wenn er aelter als RESUME_MAX_AGE ist, die Quellen
# geaendert wurden oder ein benoetigter Snapshot fehlt (und vom Add-on bei
# manuellem Abbruch bzw. endgueltigem Aufgeben). Live-Quellen (ohne Snapshot)
# werden in jeder Etappe neu abgeglichen.
RESUME_DIR="${OFFSITE_RESUME_DIR:-/var/lib/offsite-backup}"
RESUME_MAX_AGE="${RESUME_MAX_AGE:-518400}"   # 6 Tage (unter dem Wochenrhythmus)
[[ "$RESUME_MAX_AGE" =~ ^[0-9]+$ ]] || RESUME_MAX_AGE=518400
RESUME=0

# Identitaet eines Fortsetzungsstands: Quellen UND Ziel. Aendert sich eines davon
# (z. B. anderer Storage-Box-Host oder -Pfad), gilt die Merkliste nicht mehr –
# sonst wuerden Teile uebersprungen, die nie am neuen Ziel angekommen sind.
resume_sources_hash() {
  printf '%s\n%s@%s:%s:%s\n' "$SOURCES_JSON" "${OFFSITE_USER:-}" "${OFFSITE_HOST:-}" \
    "${OFFSITE_PORT:-}" "${OFFSITE_PATH:-}" | sha256sum | cut -d' ' -f1
}

# Exakter Zeilenvergleich (kein Praefix: "cpool/1" != "cpool/10").
resume_is_done() {
  [[ -f "$RESUME_DIR/done" ]] && grep -qxF -- "$1|$2" "$RESUME_DIR/done"
}

resume_mark_done() {
  printf '%s|%s\n' "$1" "$2" >> "$RESUME_DIR/done"
}

resume_done_count() {
  if [[ -f "$RESUME_DIR/done" ]]; then
    grep -c . "$RESUME_DIR/done" || true
  else
    echo 0
  fi
}

# 0, wenn noch eine NICHT fertige Snapshot-Quelle dasselbe Dataset nutzt
# (dann darf der gemeinsame Snapshot noch nicht geloescht werden).
snapshot_still_needed() {
  local want="$1" ds dest
  while IFS=$'\t' read -r ds dest; do
    [[ "$ds" == "$want" ]] || continue
    if ! resume_is_done "src" "$dest"; then return 0; fi
  done < <(jq -r '.[] | select(.snapshot==true) | [(.dataset // ""), .dest] | @tsv' <<<"$SOURCES_JSON")
  return 1
}

resume_finish() {
  rm -f "$RESUME_DIR/state" "$RESUME_DIR/done"
}

# Stellt RESUME_DIR fuer den SSH-User beschreibbar bereit (bei Nicht-root-User
# per run_root anlegen und uebereignen). Klappt das nicht, laeuft der Lauf
# trotzdem – nur ohne Fortsetzung (temporaeres Verzeichnis, kein Abbruch).
resume_prepare_dir() {
  if [[ ! -d "$RESUME_DIR" ]]; then
    mkdir -p "$RESUME_DIR" 2>/dev/null || run_root mkdir -p "$RESUME_DIR" 2>/dev/null || true
  fi
  if [[ -d "$RESUME_DIR" && ! -w "$RESUME_DIR" ]]; then
    run_root chown "$(id -u):$(id -g)" "$RESUME_DIR" 2>/dev/null || true
  fi
  if [[ ! -d "$RESUME_DIR" || ! -w "$RESUME_DIR" ]]; then
    echo "$(date '+%F %T'): WARN: $RESUME_DIR nicht beschreibbar – Lauf ohne Fortsetzungsmöglichkeit"
    RESUME_DIR="$(mktemp -d)"
  fi
}

# Setzt SNAP_TS und RESUME (1 = Fortsetzung, 0 = neuer Stand).
resume_init() {
  local state_file ts="" created="" hash="" now snap_missing=0 ds dest snap_list
  resume_prepare_dir
  state_file="$RESUME_DIR/state"
  if [[ -f "$state_file" ]]; then
    ts="$(sed -n 's/^snap_ts=//p' "$state_file")"
    created="$(sed -n 's/^created=//p' "$state_file")"
    hash="$(sed -n 's/^sources=//p' "$state_file")"
    now="$(date +%s)"
    if [[ "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}$ && "$created" =~ ^[0-9]+$ ]] \
       && (( now - created <= RESUME_MAX_AGE )) && [[ "$hash" == "$(resume_sources_hash)" ]]; then
      # Liste zuerst vollstaendig holen: scheitert jq, gilt der Stand als NICHT
      # fortsetzbar (sonst wuerde eine leere Liste "nichts fehlt" bedeuten).
      if ! snap_list="$(jq -r '.[] | select(.snapshot==true) | [(.dataset // ""), .dest] | @tsv' <<<"$SOURCES_JSON")"; then
        snap_missing=1
      fi
      while IFS=$'\t' read -r ds dest; do
        [[ -z "$ds" ]] && continue
        if resume_is_done "src" "$dest"; then continue; fi
        run_root zfs list -H -o name "${ds}@${SNAPSHOT_PREFIX}_${ts}" >/dev/null 2>&1 || snap_missing=1
      done <<<"$snap_list"
      if (( snap_missing == 0 )); then
        SNAP_TS="$ts"
        RESUME=1
        echo "$(date '+%F %T'): Fortsetzung auf Snapshot-Stand $ts ($(resume_done_count) Teile bereits übertragen)"
        return 0
      fi
      echo "$(date '+%F %T'): Fortsetzungsstand $ts verworfen (Snapshot fehlt) – neuer Stand"
    else
      echo "$(date '+%F %T'): Fortsetzungsstand verworfen (zu alt, Quellen geändert oder ungültig) – neuer Stand"
    fi
  fi
  SNAP_TS="$(date +%F_%H-%M-%S)"
  RESUME=0
  printf 'snap_ts=%s\ncreated=%s\nsources=%s\n' "$SNAP_TS" "$(date +%s)" "$(resume_sources_hash)" > "$state_file"
  : > "$RESUME_DIR/done"
}

# Verwaiste rsync/ssh-Prozesse früherer Läufe beenden. Wenn die SSH-Pipe vom
# HA-Add-on abbricht, läuft der rsync hier weiter (reparented auf init) und hält
# den pre_rsync-Snapshot-Mount offen → jeder neue Lauf scheitert am "dataset is
# busy". Wir killen sie vor dem Snapshot-Cleanup. Zu diesem Zeitpunkt existiert
# noch kein rsync des aktuellen Laufs, daher ist jeder Treffer ein Altlauf.
kill_stale_backup_procs() {
  local self=$$ parent
  parent="$(awk '{print $4}' "/proc/$self/stat" 2>/dev/null || echo 0)"
  local targets=() pid ppid
  for pid in $(pgrep -f 'ctl-rsync-offline|\.zfs/snapshot/pre_rsync' 2>/dev/null || true); do
    [[ "$pid" == "$self" || "$pid" == "$parent" ]] && continue
    targets+=("$pid")
    ppid="$(awk '{print $4}' "/proc/$pid/stat" 2>/dev/null || echo 0)"
    if [[ "$ppid" -gt 1 && "$ppid" != "$self" && "$ppid" != "$parent" ]]; then
      targets+=("$ppid")
    fi
  done
  [[ "${#targets[@]}" -eq 0 ]] && return 0

  local uniq; uniq="$(printf '%s\n' "${targets[@]}" | sort -un)"
  echo "$(date '+%F %T'): Verwaiste Backup-Prozesse gefunden – beende: $(echo "$uniq" | tr '\n' ' ')"
  # Hinweis: Schleifenkörper bzw. Pipeline müssen unter set -e/pipefail mit 0
  # enden – sonst bricht ein bereits beendeter Prozess (Erfolgsfall!) das Skript ab.
  echo "$uniq" | while IFS= read -r p; do
    [[ -n "$p" ]] && run_root kill -TERM "$p" 2>/dev/null || true
  done || true
  sleep 5
  echo "$uniq" | while IFS= read -r p; do
    if [[ -n "$p" && -d "/proc/$p" ]]; then
      echo "$(date '+%F %T'): PID $p lebt noch – SIGKILL"
      run_root kill -KILL "$p" 2>/dev/null || true
    fi
  done || true
  sleep 2
  run_root rm -f /tmp/ctl-rsync-offline-* 2>/dev/null || true
  return 0
}

# Frei konfigurierbare Quell-Mounts. Kommen als JSON-Liste vom Add-on
# (backup.sh -> $RUNDIR/backup_sources.json). Fehlt sie (Standalone), greift
# der eingebaute Default = die historisch fest verdrahteten Quellen (Parität).
DEFAULT_SOURCES_JSON='[
  {"dataset":"ZPool/BackupPC","path":"","dest":"ZPool/BackupPC","snapshot":true,"parallel":true},
  {"dataset":"","path":"/ZPool/Docker/backuppc/config","dest":"ZPool/Docker/backuppc/config","snapshot":false,"parallel":false},
  {"dataset":"","path":"/ZPool/Docker/backuppc/home","dest":"ZPool/Docker/backuppc/home","snapshot":false,"parallel":false},
  {"dataset":"","path":"/ZPool/Docker/backuppc/ssh_config","dest":"ZPool/Docker/backuppc/ssh_config","snapshot":false,"parallel":false},
  {"dataset":"","path":"/ZPool/Docker/_DockerCreate","dest":"ZPool/Docker/_DockerCreate","snapshot":false,"parallel":false}
]'
if [[ -n "${RUNDIR:-}" && -s "${RUNDIR}/backup_sources.json" ]] \
   && jq -e 'type=="array" and length>0' >/dev/null 2>&1 < "${RUNDIR}/backup_sources.json"; then
  SOURCES_JSON="$(cat "${RUNDIR}/backup_sources.json")"
  echo "$(date '+%F %T'): backup_sources aus Add-on-Konfiguration ($(jq 'length' <<<"$SOURCES_JSON") Quellen)"
else
  SOURCES_JSON="$DEFAULT_SOURCES_JSON"
  echo "$(date '+%F %T'): backup_sources nicht übergeben – verwende Standard-Mounts"
fi

kill_stale_backup_procs

# Fortsetzung pruefen (setzt SNAP_TS/RESUME) – VOR dem Aufraeumen, damit der
# Snapshot eines fortsetzbaren Laufs nicht weggeraeumt wird.
resume_init

# Verwaiste Snapshots (vorheriger Lauf) je Snapshot-Dataset aufräumen –
# ausser dem Snapshot, auf dem fortgesetzt wird.
mapfile -t SNAP_DATASETS < <(jq -r '.[] | select(.snapshot==true) | .dataset // empty' <<<"$SOURCES_JSON" | sort -u)
for ds in "${SNAP_DATASETS[@]}"; do
  [[ -z "$ds" ]] && continue
  existing="$(run_root zfs list -H -t snapshot -o name,defer_destroy -s creation -r "$ds" \
    | grep -E "^${ds}@${SNAPSHOT_PREFIX}" || true)"
  if [[ -n "$existing" ]]; then
    echo "$(date '+%F %T'): Gefundene ${SNAPSHOT_PREFIX}-Snapshots vor Cleanup ($ds):"
    echo "$existing" | while IFS= read -r line; do echo "  $line"; done
  fi
  { run_root zfs list -H -t snapshot -o name -s creation -r "$ds" \
      | grep -E "^${ds}@${SNAPSHOT_PREFIX}" || true; } \
  | while IFS= read -r snap; do
      [[ -z "$snap" ]] && continue
      if (( RESUME == 1 )) && [[ "$snap" == "${ds}@${SNAPSHOT_PREFIX}_${SNAP_TS}" ]]; then
        echo "$(date '+%F %T'): Behalte Snapshot für die Fortsetzung: $snap"
        continue
      fi
      zfs_destroy_retry "$snap"
    done
done

# SNAP_TS (gemeinsamer Zeitstempel aller Snapshots dieses Laufs) setzt resume_init.

# Alle benoetigten Snapshots VOR dem ersten Transfer anlegen: ein gemeinsamer
# Zeitpunkt fuer alle Quellen, und eine Pause waehrend einer frueheren Quelle
# verwirft den Fortsetzungsstand nicht, weil spaetere Quellen ihren Snapshot
# schon haben (resume_init verlangt die Snapshots aller offenen Quellen).
# --- Snapshot-Quelle mit path: nur ein Unterordner des Datasets (1.18.0) ---
# Ohne path wird wie bisher das ganze Dataset aus dem Snapshot kopiert. Mit path
# nur dieser Ordner, absolut unter dem Mountpoint (/ZPool/PBS/NAS) oder relativ
# dazu (PBS/NAS). Anlass: Der PBS-Datastore liegt im Wurzel-Dataset ZPool und
# wurde deshalb ohne Snapshot (live) kopiert. Ausgabe: relativer Unterpfad,
# leer = ganzes Dataset. rc 1 bei ungueltigem path.
snapshot_subpath() {
  local mp="${1%/}" p="$2" rel
  if [[ -z "$p" ]]; then
    return 0
  fi
  if [[ "$p" == /* ]]; then
    if [[ "${p%/}" == "$mp" ]]; then
      return 0
    fi
    if [[ "$p" != "$mp"/* ]]; then
      echo "path $p liegt nicht unter dem Mountpoint $mp" >&2
      return 1
    fi
    rel="${p#"$mp"/}"
  else
    rel="$p"
  fi
  rel="${rel%/}"
  case "/$rel/" in
    */../*|*/./*|*//*)
      echo "path $p enthaelt '..', '.' oder '//'" >&2
      return 1 ;;
  esac
  printf '%s' "$rel"
}

# Unter-Datasets erscheinen im Snapshot ihres Eltern-Datasets als LEERE Ordner.
# Laege eines im kopierten Bereich, fehlten seine Daten offsite, und rsync
# --delete wuerde sie am Ziel loeschen (z. B. dataset ZPool ohne path: dann
# waeren BackupPC, Image usw. leer). Deshalb Abbruch vor dem ersten Snapshot.
snapshot_children_guard() {
  local ds="$1" srcdir="$2" list name mp
  [[ "$srcdir" == "/" ]] || srcdir="${srcdir%/}"
  if ! list="$(run_root zfs list -H -o name,mountpoint -r -t filesystem "$ds")"; then
    echo "zfs list fuer $ds fehlgeschlagen" >&2
    return 1
  fi
  while IFS=$'\t' read -r name mp; do
    [[ -z "$name" || "$name" == "$ds" ]] && continue
    case "$mp" in none|legacy|-|"") continue ;; esac
    if [[ "$srcdir" == "/" || "${mp%/}" == "$srcdir" || "${mp%/}" == "$srcdir"/* ]]; then
      echo "Unter-Dataset $name (Mountpoint $mp) liegt im kopierten Bereich $srcdir" >&2
      return 1
    fi
    # Umgekehrt: Liegt der Ordner IN einem Unter-Dataset, zeigt der Snapshot des
    # Eltern-Datasets nur den darunterliegenden (veralteten oder leeren) Ordner.
    if [[ "$srcdir" == "${mp%/}"/* ]]; then
      echo "Ordner $srcdir liegt im Unter-Dataset $name (Mountpoint $mp) - dieses Dataset direkt als Quelle nehmen" >&2
      return 1
    fi
  done <<<"$list"
  return 0
}

# Ordner <basis>/<unterpfad> aufloesen und nur zurueckgeben, wenn kein Teil des
# Unterpfads ein symbolischer Link ist: Ein Link (z. B. PBS -> /ZPool/data) wuerde
# aus dem Snapshot herausfuehren und unbemerkt LIVE-Daten kopieren (Codex-Befund
# zu #20). rc 1, wenn der Ordner fehlt oder der aufgeloeste Pfad abweicht.
# Pfad + Unterpfad zusammensetzen; "/" bleibt "/" (Dataset auf / eingehaengt,
# Codex-Befund zu #20), kein doppelter Schraegstrich.
join_path() {
  local base="$1" sub="$2"
  [[ "$base" == "/" ]] || base="${base%/}"
  if [[ -z "$sub" ]]; then
    printf '%s' "$base"
  elif [[ "$base" == "/" ]]; then
    printf '/%s' "$sub"
  else
    printf '%s/%s' "$base" "$sub"
  fi
}

resolve_strict_dir() {
  local base="$1" sub="$2" path want real breal
  path="$(join_path "$base" "$sub")"
  if ! breal="$(run_root realpath -e -- "$(join_path "$base" "")")"; then
    echo "$base existiert nicht" >&2
    return 1
  fi
  want="$(join_path "$breal" "$sub")"
  if ! real="$(run_root realpath -e -- "$path")"; then
    echo "$path existiert nicht" >&2
    return 1
  fi
  if [[ "$real" != "$want" ]]; then
    echo "$path fuehrt ueber einen symbolischen Link nach $real" >&2
    return 1
  fi
  if ! run_root test -d "$real"; then
    echo "$real ist kein Ordner" >&2
    return 1
  fi
  printf '%s' "$real"
}

# Alle Snapshot-Quellen pruefen, BEVOR ein Snapshot angelegt oder etwas
# uebertragen wird: ein Konfigurationsfehler soll nichts halb kopieren.
NUM_CHECK="$(jq 'length' <<<"$SOURCES_JSON")"
for ((i=0; i<NUM_CHECK; i++)); do
  C_ENTRY="$(jq -c ".[$i]" <<<"$SOURCES_JSON")"
  [[ "$(jq -r '.snapshot // false' <<<"$C_ENTRY")" == "true" ]] || continue
  C_DS="$(jq -r '.dataset // ""' <<<"$C_ENTRY")"
  C_PATH="$(jq -r '.path // ""' <<<"$C_ENTRY")"
  C_DEST="$(jq -r '.dest' <<<"$C_ENTRY")"
  [[ -z "$C_DS" ]] && continue   # meldet die Hauptschleife als Fehler
  # In einer frueheren Etappe fertig uebertragen: wird nicht mehr gelesen,
  # also auch nicht mehr pruefen (Codex-Befund zu #20).
  if resume_is_done "src" "$C_DEST"; then
    continue
  fi
  if ! C_MP="$(run_root zfs get -H -o value mountpoint "$C_DS")"; then
    echo "$(date '+%F %T'): FEHLER: Dataset $C_DS nicht gefunden (dest=$C_DEST)"
    exit 1
  fi
  if ! C_SUB="$(snapshot_subpath "$C_MP" "$C_PATH")"; then
    echo "$(date '+%F %T'): FEHLER: ungueltiger path '$C_PATH' fuer Snapshot-Quelle (dest=$C_DEST)"
    exit 1
  fi
  # Bei einer Fortsetzung zaehlt der aufbewahrte Snapshot, nicht der Live-Stand:
  # Ein inzwischen umbenannter Live-Ordner darf die Fortsetzung nicht verhindern.
  C_BASE="$C_MP"
  if (( RESUME == 1 )) && run_root zfs list -H -o name "${C_DS}@${SNAPSHOT_PREFIX}_${SNAP_TS}" >/dev/null 2>&1; then
    C_BASE="$C_MP/.zfs/snapshot/${SNAPSHOT_PREFIX}_${SNAP_TS}"
  fi
  if ! resolve_strict_dir "$C_BASE" "$C_SUB" >/dev/null; then
    echo "$(date '+%F %T'): FEHLER: path '$C_PATH' der Snapshot-Quelle ist kein Ordner ohne symbolische Links (dest=$C_DEST)"
    exit 1
  fi
  # Unterpfad ist linkfrei geprueft -> Live-Pfad textuell fuer den Abgleich mit den Mountpoints.
  if ! C_MPR="$(run_root realpath -e -- "$C_MP")"; then
    echo "$(date '+%F %T'): FEHLER: Mountpoint $C_MP von $C_DS nicht erreichbar (dest=$C_DEST)"
    exit 1
  fi
  C_DIR="$(join_path "$C_MPR" "$C_SUB")"
  if ! snapshot_children_guard "$C_DS" "$C_DIR"; then
    echo "$(date '+%F %T'): FEHLER: Snapshot-Quelle $C_DS${C_SUB:+ (path $C_SUB)} enthaelt Unter-Datasets – mit path auf einen Ordner ohne Unter-Datasets begrenzen (dest=$C_DEST)"
    exit 1
  fi
  if [[ -n "$C_SUB" ]]; then
    echo "$(date '+%F %T'): Snapshot-Quelle $C_DS: nur Unterordner $C_SUB (dest=$C_DEST)"
  fi
done

while IFS=$'\t' read -r ds dest; do
  [[ -z "$ds" ]] && continue
  if resume_is_done "src" "$dest"; then continue; fi
  if run_root zfs list -H -o name "${ds}@${SNAPSHOT_PREFIX}_${SNAP_TS}" >/dev/null 2>&1; then
    echo "$(date '+%F %T'): Snapshot weiterverwenden (Fortsetzung): ${ds}@${SNAPSHOT_PREFIX}_${SNAP_TS}"
  else
    echo "$(date '+%F %T'): Snapshot erstellen: ${ds}@${SNAPSHOT_PREFIX}_${SNAP_TS}"
    run_root zfs snapshot "${ds}@${SNAPSHOT_PREFIX}_${SNAP_TS}"
  fi
done < <(jq -r '.[] | select(.snapshot==true) | [(.dataset // ""), .dest] | @tsv' <<<"$SOURCES_JSON")

NUM_SRC="$(jq 'length' <<<"$SOURCES_JSON")"
for ((i=0; i<NUM_SRC; i++)); do
  ENTRY="$(jq -c ".[$i]" <<<"$SOURCES_JSON")"
  S_DATASET="$(jq -r '.dataset // ""' <<<"$ENTRY")"
  S_PATH="$(jq -r '.path // ""' <<<"$ENTRY")"
  S_DEST="$(jq -r '.dest' <<<"$ENTRY")"
  S_SNAP="$(jq -r '.snapshot // false' <<<"$ENTRY")"
  S_PAR="$(jq -r '.parallel // false' <<<"$ENTRY")"
  DST_REMOTE="${OFFSITE_PATH%/}/${S_DEST#/}"
  echo "$(date '+%F %T'): Quelle $((i+1))/$NUM_SRC: $S_DEST"

  if [[ "$S_SNAP" == "true" ]]; then
    [[ -z "$S_DATASET" ]] && { echo "$(date '+%F %T'): FEHLER: snapshot=true ohne dataset (dest=$S_DEST)"; exit 1; }
    if resume_is_done "src" "$S_DEST"; then
      echo "$(date '+%F %T'): Quelle bereits in früherer Etappe übertragen – übersprungen"
      continue
    fi
    SNAP="${SNAPSHOT_PREFIX}_${SNAP_TS}"
    MP="$(zfs get -H -o value mountpoint "$S_DATASET")"
    # Snapshot wurde vor der Schleife angelegt bzw. wird weiterverwendet.
    if ! run_root zfs list -H -o name "${S_DATASET}@${SNAP}" >/dev/null 2>&1; then
      echo "$(date '+%F %T'): FEHLER: Snapshot ${S_DATASET}@${SNAP} fehlt"
      exit 1
    fi
    # path (1.18.0): nur dieser Unterordner aus dem Snapshot; vorab geprueft.
    if ! S_SUB="$(snapshot_subpath "$MP" "$S_PATH")"; then
      echo "$(date '+%F %T'): FEHLER: ungueltiger path '$S_PATH' (dest=$S_DEST)"
      exit 1
    fi
    if ! SNAP_DIR="$(resolve_strict_dir "$MP/.zfs/snapshot/$SNAP" "$S_SUB")"; then
      echo "$(date '+%F %T'): FEHLER: Ordner fehlt im Snapshot oder fuehrt ueber einen Link hinaus (dest=$S_DEST)"
      exit 1
    fi
    if [[ "$S_PAR" == "true" ]]; then
      RESUME_SRC_KEY="$S_DEST" run_rsync_parallel "$SNAP_DIR/" "$DST_REMOTE"
    else
      run_rsync "$SNAP_DIR/" "${OFFSITE_USER}@${OFFSITE_HOST}:${DST_REMOTE%/}/"
    fi
    resume_mark_done "src" "$S_DEST"
    if snapshot_still_needed "$S_DATASET"; then
      echo "$(date '+%F %T'): Snapshot bleibt für weitere Quellen desselben Datasets: ${S_DATASET}@${SNAP}"
    else
      echo "$(date '+%F %T'): Snapshot löschen: ${S_DATASET}@${SNAP}"
      zfs_destroy_retry "${S_DATASET}@${SNAP}"
    fi
  else
    [[ -z "$S_PATH" ]] && { echo "$(date '+%F %T'): FEHLER: live-Quelle ohne path (dest=$S_DEST)"; exit 1; }
    if [[ -d "$S_PATH" ]]; then
      if [[ "$S_PAR" == "true" ]]; then
        run_rsync_parallel "${S_PATH%/}/" "$DST_REMOTE"
      else
        run_rsync "${S_PATH%/}/" "${OFFSITE_USER}@${OFFSITE_HOST}:${DST_REMOTE%/}/"
      fi
    else
      # Einzeldatei (z. B. ssh_config) – ohne Trailing-Slash, --delete entfällt.
      run_rsync "$S_PATH" "${OFFSITE_USER}@${OFFSITE_HOST}:${DST_REMOTE}"
    fi
  fi
done

prune_storagebox_snapshots() {
  # Retention: haelt die Zahl der EIGENEN Offsite-Snapshots (Beschreibung
  # "Snap_...") unter OFFSITE_SNAPSHOT_KEEP, damit das Hetzner-Snapshot-Limit
  # nicht erreicht wird (sonst schlaegt die Neuerstellung fehl -> rc=1).
  # Fremde Snapshots (andere Beschreibung) werden NIE angetastet.
  local keep="${OFFSITE_SNAPSHOT_KEEP:-20}"
  [[ "$keep" =~ ^[0-9]+$ ]] || { echo "$(date '+%F %T'): Retention: ungueltiges keep=$keep – uebersprungen"; return 0; }
  (( keep < 1 )) && { echo "$(date '+%F %T'): Retention: keep<1 – uebersprungen (kein Auto-Loeschen)"; return 0; }
  local list
  list="$(curl -sS -H "Authorization: Bearer $OFFSITE_TOKEN_LOCAL" \
      "https://api.hetzner.com/v1/storage_boxes/$OFFSITE_BOX_ID/snapshots")" || {
      echo "$(date '+%F %T'): Retention: Snapshot-Liste nicht abrufbar – uebersprungen"; return 0; }
  mapfile -t own < <(jq -r '.snapshots[]? | select(.description // "" | startswith("Snap_")) | "\(.created)\t\(.id)"' <<<"$list" 2>/dev/null | sort)
  local total="${#own[@]}"
  local target=$(( keep - 1 ))        # Platz fuer den gleich neu zu erstellenden Snapshot
  (( target < 0 )) && target=0
  local to_delete=$(( total - target ))
  if (( to_delete <= 0 )); then
    echo "$(date '+%F %T'): Retention: $total eigene Snapshots (keep=$keep) – nichts zu loeschen"
    return 0
  fi
  echo "$(date '+%F %T'): Retention: $total eigene Snapshots > keep=$keep – loesche $to_delete aelteste"
  local i id created
  for (( i=0; i<to_delete; i++ )); do
    created="${own[$i]%%$'\t'*}"; id="${own[$i]#*$'\t'}"
    echo "$(date '+%F %T'): Retention: loesche Snapshot $id ($created)"
    curl -sS -X DELETE -H "Authorization: Bearer $OFFSITE_TOKEN_LOCAL" \
      "https://api.hetzner.com/v1/storage_boxes/$OFFSITE_BOX_ID/snapshots/$id" >/dev/null \
      || echo "$(date '+%F %T'): WARN: Loeschen von Snapshot $id fehlgeschlagen"
  done
  # Warten bis die (asynchronen) Loesch-Actions die Zahl gesenkt haben, damit
  # die anschliessende Neuerstellung nicht am noch vollen Limit scheitert.
  local waited=0 cnt
  while (( waited < 120 )); do
    cnt="$(curl -sS -H "Authorization: Bearer $OFFSITE_TOKEN_LOCAL" \
        "https://api.hetzner.com/v1/storage_boxes/$OFFSITE_BOX_ID/snapshots" \
        | jq -r '[.snapshots[]? | select(.description // "" | startswith("Snap_"))] | length' 2>/dev/null)"
    [[ "$cnt" =~ ^[0-9]+$ ]] && (( cnt <= target )) && { echo "$(date '+%F %T'): Retention: fertig ($cnt eigene Snapshots)"; return 0; }
    sleep 5; waited=$(( waited + 5 ))
  done
  echo "$(date '+%F %T'): Retention: Warten auf Loeschung ueberschritten – fahre fort"
}

# Ruft die Hetzner-Storage-Box-API auf und legt Status und Antwort in den
# GLOBALEN Variablen HTTP_CODE und HTTP_BODY ab.
#
# Grund fuer die Statuspruefung: "curl -sS" liefert auch bei HTTP 401/403/500
# den Exitcode 0. Ohne Pruefung sieht ein abgelehnter Aufruf wie ein leeres
# Ergebnis aus, und die Snapshot-Erstellung meldet faelschlich Erfolg.
#
# WICHTIG - nicht in eine Command Substitution setzen:
#     body="$(hetzner_api GET ...)"      # FALSCH
# Das laeuft in einer Subshell; HTTP_CODE waere dort gesetzt und im Aufrufer
# unsichtbar, was unter "set -u" den Lauf abbricht (Vorfall 2026-10-30).
# Richtig ist:
#     hetzner_api GET "/pfad"            # danach $HTTP_CODE und $HTTP_BODY lesen
#
# Aufruf: hetzner_api <METHODE> <PFAD-SUFFIX> [JSON-BODY]
# Wiederholt idempotente Aufrufe (GET/HEAD/PUT/DELETE) bei voruebergehenden
# Fehlern. POST (Snapshot anlegen) wird NICHT wiederholt: ein 5xx kann den
# Snapshot trotzdem angelegt haben, eine Wiederholung erzeugte dann ein Duplikat.
hetzner_api() {
  local method="$1" attempt=1
  while :; do
    _hetzner_api_once "$@"
    case "$method" in GET|HEAD|PUT|DELETE) : ;; *) return 0 ;; esac
    is_transient_http "$HTTP_CODE" || return 0
    (( attempt < HETZNER_API_RETRIES )) || return 0
    echo "$(date '+%F %T'): WARN: Hetzner-API $method HTTP $HTTP_CODE (Versuch $attempt/$HETZNER_API_RETRIES) - neuer Versuch in ${HETZNER_API_RETRY_SLEEP}s" >&2
    sleep "$HETZNER_API_RETRY_SLEEP"
    attempt=$(( attempt + 1 ))
  done
}

_hetzner_api_once() {
  local method="$1" suffix="$2" reqbody="${3:-}"
  local url="https://api.hetzner.com/v1/storage_boxes${suffix}"
  local out
  if [[ -n "$reqbody" ]]; then
    out="$(curl -sS -X "$method" \
      -H "Authorization: Bearer $OFFSITE_TOKEN_LOCAL" \
      -H "Content-Type: application/json" \
      -d "$reqbody" -w $'\n%{http_code}' "$url" || true)"
  else
    out="$(curl -sS -X "$method" \
      -H "Authorization: Bearer $OFFSITE_TOKEN_LOCAL" \
      -w $'\n%{http_code}' "$url" || true)"
  fi
  HTTP_CODE="${out##*$'\n'}"
  [[ "$HTTP_CODE" =~ ^[0-9]{3}$ ]] || HTTP_CODE="000"
  HTTP_BODY="${out%$'\n'*}"
  [[ "$HTTP_CODE" == "000" ]] && HTTP_BODY=""
  return 0
}

# Zaehlt die eigenen Snapshots (Beschreibung "Snap_...") auf der Box.
# Gibt die Zahl auf stdout aus, oder "-1", wenn die API nicht sauber antwortet.
count_own_snapshots() {
  # hetzner_api direkt aufrufen, NICHT in $( ) - sonst gehen HTTP_CODE und
  # HTTP_BODY in der Subshell verloren.
  hetzner_api GET "/$OFFSITE_BOX_ID/snapshots"
  if [[ "$HTTP_CODE" != "200" ]]; then
    echo "-1"; return 0
  fi
  jq -r '[.snapshots[]? | select(.description // "" | startswith("Snap_"))] | length' \
    <<<"$HTTP_BODY" 2>/dev/null || echo "-1"
}

create_storagebox_snapshot() {
  local desc; desc="Snap_$(date +%F)"
  echo "$(date '+%F %T'): Erstelle Offsite Snapshot: $desc"

  # Retention ist Hausmeisterei und darf die Erstellung nicht verhindern.
  if ! prune_storagebox_snapshots; then
    echo "$(date '+%F %T'): WARN: Snapshot-Retention fehlgeschlagen - erstelle trotzdem"
  fi

  local before; before="$(count_own_snapshots)"

  hetzner_api POST "/$OFFSITE_BOX_ID/snapshots" "{\"description\":\"$desc\"}"
  local resp="$HTTP_BODY"
  case "$HTTP_CODE" in
    200|201|202) : ;;
    401|403) echo "$(date '+%F %T'): FEHLER: Snapshot abgelehnt - API-Token ungueltig oder ohne Recht (HTTP $HTTP_CODE)"; return 1 ;;
    409)     echo "$(date '+%F %T'): FEHLER: Snapshot abgelehnt - Limit erreicht oder Box belegt (HTTP 409): $resp"; return 1 ;;
    000)     echo "$(date '+%F %T'): FEHLER: Snapshot-Aufruf ohne Antwort (Netzwerk/DNS)"; return 1 ;;
    *)       echo "$(date '+%F %T'): FEHLER: Snapshot-Aufruf HTTP $HTTP_CODE: $resp"; return 1 ;;
  esac

  local action_id
  action_id="$(jq -r '.action.id // empty' <<<"$resp" 2>/dev/null || true)"

  if [[ -n "$action_id" ]]; then
    # Asynchrone Action verfolgen - MIT Obergrenze. Ohne sie haengt der Lauf
    # unbegrenzt, wenn die Action nie einen Endzustand meldet.
    local waited=0 max_wait=1800 a status prog
    while (( waited < max_wait )); do
      hetzner_api GET "/actions/$action_id"
      a="$HTTP_BODY"
      if [[ "$HTTP_CODE" != "200" ]]; then
        echo "$(date '+%F %T'): WARN: Action-Status nicht abrufbar (HTTP $HTTP_CODE) - erneuter Versuch"
      else
        status="$(jq -r '.action.status // empty' <<<"$a" 2>/dev/null || true)"
        prog="$(jq -r '.action.progress // 0' <<<"$a" 2>/dev/null || echo 0)"
        echo "$(date '+%F %T'): Snapshot-Status: ${status:-unbekannt} (${prog}%)"
        [[ "$status" == "success" ]] && { echo "$(date '+%F %T'): Offsite Snapshot erstellt."; return 0; }
        [[ "$status" == "error" ]] && { echo "$(date '+%F %T'): FEHLER: Snapshot-Action fehlgeschlagen: $a"; return 1; }
      fi
      sleep 5; waited=$(( waited + 5 ))
    done
    echo "$(date '+%F %T'): FEHLER: Snapshot-Action $action_id ohne Endzustand nach ${max_wait}s"
    return 1
  fi

  # Keine Action-ID: nicht blind als Erfolg werten, sondern nachzaehlen.
  local after; after="$(count_own_snapshots)"
  if [[ "$before" =~ ^[0-9]+$ ]] && [[ "$after" =~ ^[0-9]+$ ]] && (( after > before )); then
    echo "$(date '+%F %T'): Offsite Snapshot erstellt (ohne Action-ID, per Nachzaehlung bestaetigt: $before -> $after)."
    return 0
  fi
  echo "$(date '+%F %T'): FEHLER: Snapshot nicht nachweisbar angelegt (vorher=$before nachher=$after). Antwort: $resp"
  return 1
}
prune_vzdump_files() {
  # Retention fuer vzdump-lxc-901-* Dateien auf Hetzner.
  # VZDUMP_KEEP steuert die maximale Anzahl (default 10).
  # Loescht aelteste Dateien via SFTP.
  local keep="${VZDUMP_KEEP:-10}"
  [[ "$keep" =~ ^[0-9]+$ ]] || { echo "$(date '+%F %T'): vzdump-Retention: ungueltiges keep=$keep - uebersprungen"; return 0; }
  (( keep < 1 )) && { echo "$(date '+%F %T'): vzdump-Retention: keep<1 - uebersprungen"; return 0; }

  local dump_dir="${OFFSITE_PATH}/ZPool/VMGuest/VMBackup/dump"
  local ssh_e="ssh -p ${OFFSITE_PORT} -o BatchMode=yes -o StrictHostKeyChecking=no"

  # Dateien auflisten (rsync --list-only), nur vzdump-lxc-901-*.tar.zst, nach Name sortiert (= chronologisch)
  local files
  files=$(rsync --list-only -e "$ssh_e" \
    "${OFFSITE_USER}@${OFFSITE_HOST}:${dump_dir}/" 2>/dev/null \
    | awk '{print $NF}' | grep '^vzdump-lxc-901-.*\.tar\.zst$' | sort)

  local total
  total=$(echo "$files" | grep -c . 2>/dev/null || echo 0)
  [[ "$total" =~ ^[0-9]+$ ]] || total=0

  if (( total <= keep )); then
    echo "$(date '+%F %T'): vzdump-Retention: $total Dateien (keep=$keep) - nichts zu loeschen"
    return 0
  fi

  local to_delete=$(( total - keep ))
  echo "$(date '+%F %T'): vzdump-Retention: $total Dateien > keep=$keep - loesche $to_delete aelteste"

  # Aelteste via SFTP loeschen
  local sftp_cmds="" i=0
  while IFS= read -r fname; do
    (( i >= to_delete )) && break
    [[ -z "$fname" ]] && continue
    echo "$(date '+%F %T'): vzdump-Retention: loesche ${dump_dir}/${fname}"
    sftp_cmds+="rm ${dump_dir}/${fname}"$'\n'
    i=$(( i + 1 ))   # NICHT (( i++ )): liefert bei i==0 rc=1 -> set -e bricht ab
  done <<< "$files"

  if [[ -n "$sftp_cmds" ]]; then
    printf '%s' "$sftp_cmds" | sftp -P "$OFFSITE_PORT" \
      -o BatchMode=yes -o StrictHostKeyChecking=no \
      "${OFFSITE_USER}@${OFFSITE_HOST}" >/dev/null 2>&1 \
      && echo "$(date '+%F %T'): vzdump-Retention: fertig" \
      || echo "$(date '+%F %T'): vzdump-Retention: SFTP-Fehler (nicht kritisch)"
  fi
}
# --- Abschluss -------------------------------------------------------------
# Reihenfolge nach Wichtigkeit: Der Offsite-Snapshot ist der eigentliche Wert
# dieses Laufs (er ist der Wiederherstellungspunkt). Aufraeumarbeiten duerfen
# ihn nicht verhindern - genau das ist zwischen 2026-09-25 und 2026-10-30
# passiert, als die vzdump-Retention den Lauf vorzeitig beendete.
# Der Aufruf in einer if-Bedingung setzt set -e fuer die Funktion aus, sodass
# ein Fehler darin den Lauf nicht mehr abbricht.
FINAL_RC=0

# Ab hier ist der Transfer aller Quellen abgeschlossen. Der Etappen-Modus in
# api.py pausiert einen Lauf nur VOR diesem Punkt (danach folgen nur noch
# Hetzner-API-Schritte, die das NAS nicht belasten).
echo "$(date '+%F %T'): Transfer aller Quellen abgeschlossen"
if [[ -n "${RUNDIR:-}" && -d "${RUNDIR}" ]]; then
  : > "${RUNDIR}/transfer_done"
fi

if ! prune_vzdump_files; then
  echo "$(date '+%F %T'): WARN: vzdump-Retention fehlgeschlagen - Lauf wird fortgesetzt"
fi

if ! create_storagebox_snapshot; then
  echo "$(date '+%F %T'): FEHLER: Offsite-Snapshot wurde NICHT erstellt"
  FINAL_RC=1
fi

reset_ssh_master

if (( FINAL_RC == 0 )); then
  # Vollstaendig durch: Fortsetzungsstand verwerfen. Bei einem Fehler bleibt er
  # (begrenzt durch RESUME_MAX_AGE), damit ein erneuter Versuch nicht von vorn beginnt.
  resume_finish
  echo "$(date '+%F %T'): Fertig."
else
  echo "$(date '+%F %T'): Fertig - MIT FEHLERN (rc=$FINAL_RC)"
fi
exit "$FINAL_RC"
