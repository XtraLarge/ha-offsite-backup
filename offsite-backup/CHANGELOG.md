# Changelog

## 1.21.2 - 2026-12-25

### Behoben
- **rsync-Dateiliste nicht mehr im RAM.** Die Liste der geänderten Dateien je Lauf
  (`--log-file`) lag in `/tmp/rsync_itemized.log` – auf dem ZFS-Host ein tmpfs,
  also Arbeitsspeicher: nach dem Wochenlauf vom 24.12. 385 MB, früher bis 1,5 GB,
  jeweils bis zum nächsten Lauf. Jetzt unter `/var/log/offsite-backup/`
  (`rsync_itemized_<Zeit>.log`, eine Datei je Etappe), nach dem Lauf mit gzip
  komprimiert, nach 35 Tagen gelöscht (`RSYNC_LOG_DAYS`). Der alte Ort wird beim
  nächsten Lauf geräumt.

## 1.21.1 - 2026-12-22

### Behoben
- PBS-Prüfumgebung: Beenden (und der Rückbau eines gescheiterten Starts) entfernt
  auch die LXC-Laufzeitdateien des Containers (`/var/lib/lxc/9901`), die Proxmox
  beim Löschen stehen lässt (Live-Test 2026-12-22). Nur, wenn es den Container
  nicht mehr gibt und darunter nichts eingehängt ist.

## 1.21.0 - 2026-12-22

### Neu
- **PBS-Prüfumgebung auf der Offsite-Kopie.** Neue Karte: ein vorübergehender
  PBS (Container 9901 aus der neuesten vzdump-Sicherung des PBS) arbeitet auf der
  Nebenablage einer Rückholung des PBS-Datenspeichers – nur lesend, ohne Jobs,
  per DHCP im Netz. In Proxmox erscheint er als Speicher `PBS-OFFSITE` zum
  Durchsehen und Wiederherstellen; „Alle Sicherungen prüfen“ verifiziert die ganze
  Kopie. Beenden entfernt Speicher und Container. Sicherheitsregeln: nie der echte
  Datenspeicher (Einbindungen aus der Sicherung werden vor dem ersten Start entfernt
  und geprüft), nur freie VMID, die VMID ist aus „alle Gäste“-Sicherungsjobs
  ausgenommen, gelöscht/entfernt wird nur Eigenes, Rückbau bei gescheitertem Start.
- Solange die Prüfumgebung läuft, lässt sich ihre Nebenablage weder neu befüllen
  noch umschalten noch aufräumen (Add-on und Rückhol-Skript prüfen das).

## 1.20.0 - 2026-12-22

### Neu
- **Gruppierte Teile beim parallelen Abgleich** (Backup und Rückholung). Bisher
  wurde jedes Verzeichnis der Tiefe 2 ein eigener Teil mit eigener
  ssh-Verbindung. Für den PBS-Datenspeicher wären das 65536 winzige Teile
  (`.chunks/0000` … `ffff`) – langsamer als ein einzelner Strom. Jetzt werden
  Verzeichnisse mit 1024 oder mehr Unterverzeichnissen nach dem ersten Zeichen
  gruppiert (für `.chunks` 16 Teile); `--delete` wirkt nur innerhalb der Gruppe.
  Damit kann der PBS-Datenspeicher mit `parallel: true` laufen. BackupPC
  (128 bzw. wenige Dutzend Unterverzeichnisse) ist davon nicht betroffen.

### Geändert
- Die BackupPC-Pool-Härtung `--chmod=Fo-x` gilt beim parallelen Abgleich nur
  noch für einen BackupPC-Datenbaum (`cpool/` und `pc/` in der Wurzel); andere
  parallele Quellen behalten ihre Modes 1:1.

## 1.19.1 - 2026-12-21

### Behoben
- **Eigentümer nach der Rückholung.** Die Storage Box speichert keine fremden
  Eigentümer: alles kam mit der uid/gid des Box-Benutzers zurück (Live-Test
  2026-12-21, z. B. BackupPC-Konfiguration 527284:527284 statt 1000:1000). Nach
  jeder Übertragung von der Box setzt rsync beim Empfang den Eigentümer der
  Quelle (`--chown`, Setuid/Setgid bleiben erhalten): Vorgabe `owner: "uid:gid"` in `backup_sources`, sonst
  der heutige Eigentümer des Ziels. Ohne beides gibt es einen Hinweis in Vorschau
  und Protokoll. Rechte und Zeitstempel bewahrt die Box.
- **PBS-Stichprobe liest wirklich**: verify mit `--ignore-verified false`; vorher
  meldete PBS bei kürzlich geprüften Sicherungen nur "SKIPPED: recently verified"
  (Live-Test 2026-12-21).
- Keine "Beendet"-Zeilen mehr im Rückhol-Protokoll.

## 1.19.0 - 2026-12-21

### Neu
- **Offsite zurückholen.** Jede Sicherungsquelle lässt sich von der Storage Box
  zurückholen – aktueller Stand oder ein Storage-Box-Snapshot – in eine
  Nebenablage (`<pool>/OffsiteRestore/<id>`, ändert nichts am Bestand) oder an den
  Originalort. Läuft losgelöst auf dem ZFS-Host wie das Backup (screen, Key nur im
  RAM), mit Fortschritt, Protokoll, Fortsetzen, Umschalten, Zurückrollen und
  Aufräumen. Am Originalort: Backup-Sperre, betroffene Dienste (BackupPC, PBS)
  gestoppt und geprüft, Sicherungs-Snapshot `@pre_restore_<id>` vor der ersten
  Änderung, exakter Spiegel, danach Dienste starten und testen (BackupPC
  `serverMesg`, PBS Datastore + Stichprobe per verify). Bestätigung per Wort.
- Neue Option `backuppc_lxc_vmid` (LXC, in dem der BackupPC-Docker läuft).

### Geändert
- **PBS-Server wiederherstellen** legt den Container nur noch aus einer vzdump-Datei
  auf dem ZFS-Host an (die Daten holt „Offsite zurückholen“). Kein Hetzner-Zugriff
  und kein dauerhafter Schlüssel auf dem ZFS-Host mehr; läuft der ursprüngliche PBS
  noch, wird der neue Container nicht gestartet.
- Entfernt: alter BackupPC-Restore (seit 1.18.1 gesperrt) und die Optionen
  `nas_hetzner_key`, `backuppc_docker_host`, `backuppc_data_path`,
  `backuppc_config_path`, `backuppc_home_path`, `backuppc_sshconfig_path`,
  `pbs_lxc_data_zfs_dataset`, `pbs_lxc_hetzner_pbs_path`, `pbs_lxc_pve_node`.

### Sicherheit
- **ssh-agent endet mit dem Lauf, auch bei Abbruch.** Nach einem abgebrochenen
  Backup blieb der Agent mit dem Offsite-Key als Waise im RAM des ZFS-Hosts.
  Der Bootstrap beendet jetzt bei TERM/HUP/INT Lauf (samt rsync/ssh) und Agent,
  der Key trägt eine Lebensdauer, und der Abbruch im Add-on beendet den Agent
  zusätzlich gezielt (`agent.pid`).
- Kein Backup während einer Rückholung und solange eine Rückholung an den
  Originalort unvollständig ist (Add-on und Start-Skript auf dem ZFS-Host).
- Vor jedem Schreiben an den Originalort prüft die Rückholung zur Laufzeit: das
  Ziel liegt auf dem eingehängten Dataset, dessen Snapshot schützt; Ziele in einer
  Einbindung des PBS-Containers stoppen den PBS, auch wenn der gespeicherte Plan
  nichts davon wusste. PBS gilt nur als gestoppt, wenn Proxy und Backend aus sind.
- Gemeinsame Sperre auf dem ZFS-Host (/run/lock/offsite-job.lock): Backup- und
  Rückhol-Start prüfen und starten darunter, beide Läufe halten sie für ihre
  Laufzeit. Ein Backup, das wegen einer Rückholung nicht startet, endet mit rc 76
  (Etappen-Modus wartet, statt als Fehler zu zählen).

### Tests
- `tests/restore_engine_test.sh` (Rückhol-Maschine gegen Attrappen, inkl.
  Abbruch, Fortsetzen, Zurückrollen, Fehlerfälle), `tests/restore_plan_test.py`
  (Planung, Bestätigung, Start-Skript), `tests/bootstrap_agent_test.sh`.
- Tests hinterlassen keine Verzeichnisse mehr in `/tmp`.

## 1.18.1 - 2026-12-21

### Sicherheit
- **PBS-Container-Restore stellt nie ueber eine vergebene VMID wieder her.** Vorbelegt
  war VMID 901 (der laufende PBS), dazu `pct restore --force` ohne Rueckfrage: ein
  Klick haette den produktiven PBS ueberschrieben. Jetzt: Pruefung im ganzen Cluster
  ueber die Cluster-API (`pvesh get /cluster/resources --type vm`), kein `--force`,
  Rueckfrage im Dashboard. Ist die Pruefung nicht moeglich (NAS nicht erreichbar,
  Cluster-Dateisystem nicht verfuegbar, unlesbare Antwort), startet nichts.
- **Alter BackupPC-Restore gesperrt.** Er stoppte einen falsch benannten Container und
  ueberschrieb dann den Pool des weiterlaufenden BackupPC (`rsync --delete`). Ersatz
  folgt als "Offsite zurueckholen".

### Behoben
- **Snapshot-Pfad der Storage Box:** `/home/.zfs/snapshot/<name>` statt
  `/home/.snapshots/<name>` (gibt es nicht). Rueckholung aus aelteren Staenden
  funktionierte deshalb nie, nur der Live-Stand.

Test: `tests/restore_safety_test.py`.

## 1.18.0 - 2026-12-21

### Neu
- **Snapshot-Quellen koennen auf einen Unterordner begrenzt werden.** Bei
  `snapshot: true` legt `path` jetzt fest, welcher Ordner des Datasets aus dem
  Snapshot kopiert wird: absolut unter dem Mountpoint (`/ZPool/PBS/NAS`) oder
  relativ dazu (`PBS/NAS`). Ohne `path` bleibt alles wie bisher (ganzes
  Dataset). Anlass: Der PBS-Datastore lag im Wurzel-Dataset und wurde deshalb
  ohne Snapshot live kopiert; lief dabei ein PBS-Backup oder eine GC, war die
  Offsite-Kopie nicht stimmig. Jetzt: `dataset: ZPool`, `path: /ZPool/PBS/NAS`,
  `snapshot: true` - der PBS laeuft weiter, die Kopie ist konsistent.

### Sicherheit
- **Abbruch, wenn eine Snapshot-Quelle Unter-Datasets enthaelt.** Sie
  erscheinen im Snapshot des Eltern-Datasets als leere Ordner; rsync
  `--delete` haette ihre Daten am Ziel geloescht. Geprueft wird fuer alle
  Snapshot-Quellen vor dem ersten Snapshot, ebenso ein ungueltiger `path`
  (ausserhalb des Mountpoints, `..`). Test: `tests/snapshot_path_test.sh`.

## 1.17.0 - 2026-12-17

### Geaendert
- **Pause im Etappen-Modus meldet `paused` statt `failed`.** Bisher sah eine
  geplante Pause (BackupPC aktiv) fuer HA-Automationen und Monitoring wie ein
  Fehlschlag aus (Fehlalarm 2026-12-16). Der MQTT-Status enthaelt dazu
  `catchup_since`, damit eine Pause, die nicht weiterkommt, trotzdem auffaellt.
  Echte Fehler bleiben `failed`.

### Neu
- **Drosselung des Transfers.** Optionen `rsync_parallel_jobs` (1-16, Standard 6)
  und `rsync_low_priority` (Standard an: rsync mit `nice -n 19` und
  `ionice -c 3`). Anlass: der Wochenlauf brachte am 2026-12-16 den ZFS-Pool
  der NAS an die Grenze (Timeouts bei Proxy und PBS).

## 1.16.0 - 2026-12-11

### Neu
- **Fortsetzung auf demselben Snapshot.** Im Etappen-Modus (1.15.0) verwarf
  jede Pause den ZFS-Snapshot, und die naechste Etappe musste alle Pool-Teile
  von vorn vergleichen (2026-12-11: Etappe 2 lief 13 min und uebertrug keine
  einzige Datei). Jetzt bleiben bei Pause und geplanter Absturz-Wiederaufnahme
  der Snapshot und eine Merkliste der fertigen Teile auf dem ZFS-Host
  (`/var/lib/offsite-backup`). Die naechste Etappe arbeitet auf demselben
  Snapshot weiter und uebertraegt nur noch die offenen Teile - ein
  einheitlicher Stand ueber alle Etappen.
- Verworfen wird der Stand bei manuellem Abbruch, wenn die Absturz-
  Wiederaufnahme aufgibt, wenn er aelter als 6 Tage ist (`RESUME_MAX_AGE`),
  wenn sich die Quellen geaendert haben oder ein benoetigter Snapshot fehlt.
  Scheitert die Auswertung der Quellen (jq), wird sicherheitshalber neu
  begonnen. Nach erfolgreichem Abschluss wird der Stand geloescht.
- Fertige Teile zaehlen im Fortschritt mit ("Shard fertig: … (aus frueherer
  Etappe)").
- Test `tests/resume_snapshot_test.sh` (nachgebildetes zfs: Fortsetzung,
  Verwerfen, Fail-safe bei jq-Fehler, exakte Merkliste, Quellcode-Guards) und
  Erweiterung von `tests/catchup_test.py` (Aufraeumen behalten/verwerfen).

## 1.15.0 - 2026-12-10

### Neu
- **Etappen-Modus: Offsite-Lauf richtet sich dynamisch nach BackupPC.** Der
  Waechter in `api.py` prueft waehrend des Transfers jede Minute, ob auf dem
  ZFS-Host BackupPC-Prozesse laufen (gleiches Muster wie die BackupPC-Sperre in
  `backup_nas.sh`). Ist BackupPC zweimal in Folge aktiv, pausiert der Lauf:
  NAS-Lauf beenden, Snapshot verwerfen, Status `failed` mit Grund
  "Pausiert: BackupPC aktiv …", persistenter Marker `/data/catchup-pending`.
  Ist BackupPC danach 30 min ununterbrochen ruhig, startet die naechste Etappe
  automatisch; rsync uebertraegt nur den Rest. Keine festen Uhrzeiten.
- Endet ein Lauf mit rc=75 (BackupPC beim Start aktiv), uebernimmt ebenfalls der
  Etappen-Modus, statt bis zum naechsten Wochentermin zu warten.
- `backup_nas.sh` markiert das Transferende (`transfer_done` im RunDir); danach
  (Hetzner-Snapshot, Retention) wird nicht mehr pausiert.
- Ein manueller Abbruch, ein vollstaendiger Lauf, ein echter Fehler oder ein
  Permanent-Fehler beenden den Etappen-Modus. Abschaltbar zusammen mit
  `auto_resume_backup: false`.
- Test `tests/catchup_test.py` (Pause, Fortsetzung, Abbruch, Abschluss,
  echte Shell-Abfrage, Muster-Gleichheit, Position des Transfer-Markers).

## 1.14.7 - 2026-12-10

### Behoben
- **BackupPC-Sperre aus 1.14.6 konnte vom Haenger-Waechter abgeschossen
  werden** (Codex-Befund zu PR #15). Die Sperre wartet bis zu 3600 s, schrieb
  dabei aber nur beim ersten Durchlauf ins `run.log`. Der Waechter in `api.py`
  wertet ein `run.log`, das laenger als `STALL_SECS` (1800 s) still ist, als
  Haenger, beendet den Lauf und startet ihn ggf. automatisch neu. Jetzt
  schreibt jede Pruefung eine Lebenszeichen-Zeile, und das Pruefintervall ist
  auf hoechstens 600 s begrenzt. Test `tests/backuppc_guard_test.sh` prueft
  beides gegen `STALL_SECS` aus `api.py`.

## 1.14.6 - 2026-12-10

### Behoben
- **Offsite-Lauf konnte parallel zu BackupPC starten.** Nichts hinderte
  einen manuellen Start oder eine automatische Wiederaufnahme daran, den
  ZFS-Snapshot mitten im `BackupPC_nightly` anzulegen und stundenlang
  parallel zu den Sicherungen zu lesen. Folge am 2026-12-09/10: nur
  crash-konsistenter Stand eines halb aktualisierten Pools, Nightly 7 h 50 min
  statt 1,5-3 h, refCount-Fehler, abgebrochene BackupPC-Sicherungen.
- **Neu: BackupPC-Sperre** in `backup_nas.sh`, vor dem ersten Snapshot. Sind
  auf dem ZFS-Host BackupPC-Prozesse aktiv (`BackupPC_dump`,
  `BackupPC_nightly`, `BackupPC_refCountUpdate`, `BackupPC_restore`,
  `BackupPC_archive`, `rsync_bpc` - auch aus einem Container heraus
  sichtbar), wartet der Lauf bis `BACKUPPC_GUARD_WAIT` Sekunden (Standard
  3600, Pruefung alle 60 s). Bleibt BackupPC aktiv, endet der Lauf mit
  rc=75 ohne Snapshot; der Status nennt den Grund ("Nicht gestartet:
  BackupPC aktiv"). Gilt fuer geplante, manuelle und wiederaufgenommene
  Laeufe. Abschaltbar mit `BACKUPPC_GUARD=0`.
- Abgedeckt durch `tests/backuppc_guard_test.sh` (nachgebildetes pgrep,
  Mustertest gegen echte Kommandozeilen, Quellcode-Guard).

## 1.14.5 - 2026-12-09

### Behoben
- **Ein einzelner Serverfehler der Hetzner-API brach den ganzen Lauf ab.**
  `check_offsite_token()` wertete jeden Status ausser 200 als endgueltig;
  am 2026-12-09 kostete ein einmaliges HTTP 500 im Token-Check das
  Wochen-Backup (`FEHLER: Token-Check HTTP 500`, Abbruch nach 11 s, Token
  war gueltig). Voruebergehende Fehler (keine Antwort, 429, 5xx) werden
  jetzt wiederholt: bis zu `HETZNER_API_RETRIES` Versuche (Standard 5) im
  Abstand von `HETZNER_API_RETRY_SLEEP` Sekunden (Standard 60). 401/403/404
  bleiben sofort endgueltig.
- **Gleiche Luecke in `hetzner_api()`** (Snapshot-Liste, Action-Status):
  idempotente Aufrufe (GET/HEAD/PUT/DELETE) werden ebenso wiederholt. POST
  (Snapshot anlegen) bewusst nicht, weil ein 5xx den Snapshot trotzdem
  angelegt haben kann und eine Wiederholung ein Duplikat erzeugte.
- Abgedeckt durch `tests/hetzner_api_retry_test.sh` (nachgebildetes curl,
  mit Kontroll-Negativ gegen die alte Form).

## 1.14.4 - 2026-11-04

### Behoben
- **Screen-Session-Pruefung auf der NAS war unter pipefail nicht
  deterministisch.** Der Launcher (`backup.sh`, remote unter
  `set -euo pipefail`) pruefte laufende Sessions mit `printf … | grep -q`.
  `grep -q` beendet sich beim ersten Treffer; schreibt `printf` dann noch,
  wird die Pipeline durch SIGPIPE zu rc=141 und das `if` faelschlich
  verneint (Session laeuft, gemeldet wird `__START_FAILED__` bzw. ein
  Doppelstart). Jetzt Bash-Mustervergleich ohne Pipe. Gleiche Fehlerklasse
  wie der Startabbruch in BackupPC Recovery 2.2.2; abgedeckt durch
  `tests/pipefail_sigpipe_test.sh`.

## 1.14.3 - 2026-10-30

### Behoben (kritisch) - Regression aus 1.14.1
- **`hetzner_api()` gab HTTP_CODE in einer Subshell zurueck.** Die Funktion
  setzte `HTTP_CODE` und schrieb den Body auf stdout, wurde aber in einer
  Command Substitution aufgerufen (`body="$(hetzner_api GET ...)"`). Die
  laeuft in einer Subshell: die Zuweisung war im Aufrufer nie sichtbar, und
  unter `set -u` brach der folgende Lesezugriff den Lauf ab:

      backup_nas.sh: Zeile 418: HTTP_CODE ist nicht gesetzt.
      backup_nas.sh: Zeile 438: HTTP_CODE ist nicht gesetzt.
      Bootstrap beendet (rc=1)

  Der Abbruch kam **nach** dem erfolgreichen POST, der Offsite-Snapshot
  entstand also - der Lauf meldete trotzdem `rc=1`, und die Abschlussschritte
  (`reset_ssh_master`, sauberer Exit-Code) liefen nicht mehr.

  Korrektur: `hetzner_api()` gibt nichts mehr auf stdout aus, sondern setzt die
  globalen Variablen `HTTP_CODE` und `HTTP_BODY`. Alle drei Aufrufstellen rufen
  sie jetzt direkt auf, ohne `$( )`. Beide Variablen werden am Skriptanfang
  initialisiert, damit ein Lesezugriff unter `set -u` nie abbricht.

### Bestaetigt
Der Lauf vom 2026-10-30 belegt, dass die Korrekturen aus 1.14.1 greifen:
- Die vzdump-Retention lief **vollstaendig** durch (5 Dateien geloescht statt
  Abbruch nach der ersten).
- Die Snapshot-Retention lief durch: 7 eigene Snapshots auf `keep=5` reduziert.
- `Snap_2026-10-30` wurde erstellt - der erste neue Wiederherstellungspunkt
  seit dem 2026-09-24.

### Tests
- Neu: `tests/subshell_httpcode_test.sh` mit Positiv-, Kontroll-Negativ-,
  Quellcode- und Init-Guard. Er faengt jeden `hetzner_api`-Aufruf in einer
  Command Substitution sowie fehlende Vorinitialisierung ab und haette 1.14.1
  in der CI blockiert (3 Fundstellen). In `validate.yml` eingebunden.

## 1.14.2 - 2026-10-30

### Sicherheit / Oeffentliches Repo
- **Interne Adressen aus getrackten Dateien entfernt.** Das Repository ist
  oeffentlich; Standardwerte sind jetzt leer oder generische Platzhalter, die
  echten Werte stehen ausschliesslich in den Add-on-Optionen der jeweiligen
  Installation. Betroffen: `pbs_server_host`, `backuppc_docker_host`,
  `pve_host` (Defaults in `config.yaml`), die zugehoerigen Fallbacks und der
  UI-Platzhalter in `api.py` sowie `tests/pbs-recovery/run_all.sh` und
  `smoke.py`. In bestehenden Installationen sind diese Optionen explizit
  gesetzt — die Umstellung aendert dort nichts.
- **SMTP des BackupPC-Containers ist konfigurierbar.** `SMTP_HOST` und
  `SMTP_MAIL_DOMAIN` waren im docker-run-Template hartkodiert. Neue optionale
  Optionen `backuppc_smtp_host` / `backuppc_smtp_domain`; sind sie leer,
  entfallen die `-e` Flags. Absichtlich keine Platzhalter: die haetten den
  Mailversand eines neu angelegten Containers still kaputtgemacht.
- **Leak-Guard erweitert.** `scripts/naming-guard.sh` erkennt jetzt zusaetzlich
  Hetzner-Storage-Box-Accounts (`u<nummer>.your-storagebox.de`, `u<nummer>@`)
  sowie die privaten Netze 192.168.0.0/16 und 172.16.0.0/12. Die Erweiterung <!-- naming-guard:allow: CIDR-Notation der Bereiche, keine echte Adresse -->
  hat sofort einen echten Account in `tests/pbs-recovery/smoke.py` gefunden,
  den das bisherige Muster nicht sah.
- **Neu: `.naming-guard-allow`** fuer nachweisliche Platzhalter in der
  Dokumentation (`u123456...`, `192.168.1.10`), jeweils mit Begruendung.

### Entwicklung
- **Neu: Pre-Commit-Hook** (`.githooks/pre-commit`), aktiviert mit
  `bash scripts/install-git-hooks.sh`. Er laesst denselben Leak-Guard vor jedem
  Commit laufen und blockiert mit Fundstellen und Handlungsanweisung.
  Hintergrund: Bisher schlug der Guard erst in der CI an — also nach dem Push,
  wenn die Daten bereits oeffentlich sind. Dort bekommt man sie nur noch per
  History-Rewrite weg, und veroeffentlicht bleiben sie trotzdem.
- README.de.md: Abschnitt "Entwicklung" mit dem Grundsatz (echte Werte nur in
  Optionen/Env), der Hook-Installation und den beiden Ausnahme-Mechanismen.

## 1.14.1 - 2026-10-30

### Behoben (kritisch)
- **Offsite-Snapshots entstanden seit 2026-09-24 nicht mehr.** In
  `prune_vzdump_files()` (neu in 1.14.0) stand `(( i++ ))` als eigenstaendiges
  Kommando. Die Post-Inkrement-Form liefert den ALTEN Wert als arithmetisches
  Ergebnis; ist der 0, setzt bash den Exitstatus auf 1 — unter `set -e` beendet
  das den gesamten Lauf, und zwar in der ERSTEN Schleifeniteration.
  `backup_nas.sh` starb dadurch nach dem rsync, bevor
  `create_storagebox_snapshot` lief. Die Daten wurden weiterhin synchronisiert,
  aber es entstand fuenf Wochen lang kein neuer Wiederherstellungspunkt, und
  die Snapshot-Retention lief ebenfalls nicht mehr. Der Lauf meldete nur ein
  generisches `rc=1`. Korrektur: `i=$(( i + 1 ))`.

### Haertung
- **Reihenfolge nach Wichtigkeit.** `prune_vzdump_files` und
  `prune_storagebox_snapshots` werden jetzt in `if !`-Bedingungen aufgerufen.
  Damit setzt bash `set -e` fuer diese Funktionen aus: Aufraeumarbeiten koennen
  den Offsite-Snapshot nicht mehr verhindern, sondern erzeugen nur noch eine
  WARN-Zeile. Der Snapshot ist der eigentliche Wert des Laufs.
- **Keine stillen API-Fehler mehr.** Neue Hilfsfunktion `hetzner_api()` prueft
  den HTTP-Status jedes Storage-Box-Aufrufs. Bisher lieferte `curl -sS` auch
  bei HTTP 401/403/500 den Exitcode 0 — ein abgelehnter Aufruf sah aus wie ein
  leeres Ergebnis, und die Snapshot-Erstellung meldete faelschlich Erfolg.
  401/403/409 und Netzwerkfehler werden jetzt benannt und fuehren zu rc=1.
- **Erfolg wird nachgewiesen, nicht angenommen.** Liefert die API keine
  Action-ID, zaehlt `create_storagebox_snapshot` die eigenen Snapshots vor und
  nach dem Aufruf und meldet nur dann Erfolg, wenn die Zahl gestiegen ist.
- **Kein unbegrenztes Warten.** Die Verfolgung der asynchronen Snapshot-Action
  lief in `while true` ohne Abbruchkriterium und konnte unbegrenzt haengen.
  Jetzt mit Obergrenze (1800 s), danach rc=1.
- **Eindeutiger Abschluss.** `backup_nas.sh` endet mit explizitem
  `exit $FINAL_RC` und meldet im Log "Fertig." bzw. "Fertig - MIT FEHLERN".

### Tests
- Neu: `tests/vzdump_retention_abort_test.sh` mit Positiv-, Kontroll-Negativ-
  und Quellcode-Guard-Fall. Der Guard faengt jede eigenstaendige
  `(( x++ ))`/`(( x-- ))`-Form in `backup_nas.sh` ab und haette 1.14.0 in der
  CI blockiert. In `validate.yml` als Teil der Unit-Tests eingebunden.

## 1.8.0 - 2026-09-24

### Neu
- Dashboard: neue Karte "Offsite (Hetzner)" zeigt belegten Platz der Storage Box
  (used / quota in GB + Prozent) sowie Anzahl eigener Backup-Snapshots ggue.
  dem konfigurierten Limit (`offsite_snapshot_keep`). Aufklappbare Snapshot-Liste
  (Datum + Beschreibung) ueber den "Snapshots anzeigen"-Button.
- API: neuer Endpunkt `GET /api/offsite_info` — fragt Hetzner-REST-API ab
  (Box-Details + Snapshot-Liste), filtert eigene Snapshots (Prefix "Snap_"),
  gecacht 5 Minuten (kein Request-Spam beim Dashboard-Refresh).
- Retention (`offsite_snapshot_keep`, Standard 20) war bereits in `backup_nas.sh`
  implementiert; wird nun im Dashboard sichtbar neben der aktuellen Anzahl.


## 1.7.3 - 2026-08-02

### Behoben/Neu
- `--mkpath` im Offsite-rsync (`scripts/backup_nas.sh`, sowohl `RSYNC_OPTS` als
  auch der Parallel-`skel_opts`): rsync legt jetzt fehlende Eltern-Pfad-
  komponenten des Ziels auf der Hetzner-Box selbst an. Noetig fuer NEUE
  verschachtelte `backup_sources`-dests, deren Remote-Parent noch nicht
  existiert (z. B. `ZPool/VMGuest`, `ZPool/PBS/NAS` aus #1054). Ohne --mkpath
  scheiterte der Lauf 2026-08-01 reproduzierbar mit `mkdir
  "/home/ZPool/VMGuest/VMBackup" failed: No such file or directory` (rsync
  error code 11). --mkpath gibt es ab rsync 3.2.3 (nas-Sender 3.4.1,
  Box-Receiver 3.2.7 — beide unterstuetzen es). Regressionstest (positiv +
  Kontroll-negativ): `tests/rsync_mkpath_test.sh`.

## 1.7.2 - 2026-07-23

### Behoben
- `backup_started_at` wird jetzt aus dem authoritativen NAS-Run-State abgeleitet
  (persistenter Marker `/data/backup-started-at`, gesetzt/geloescht ueber
  `_nas_backup_state`/`is_backup_running`) statt aus dem `_run_backup`-Global.
  URSACHE des Rueckfalls (#1627): der GEPLANTE Lauf wird NAS-seitig gestartet –
  kein Addon-Scheduler ruft `_run_backup`, also blieb `backup_started_at` bei
  geplanten Laeufen `null`. Das Icinga-Plugin fiel dadurch auf `last_run`
  zurueck und meldete waehrend des Laufs 2026-07-22 20:00 erneut faelschlich
  `CRITICAL: STALLED >24h` (`started=? run_age=56.96h`). Jetzt ist
  `backup_started_at` fuer die gesamte Laufdauer und ueber ALLE Startpfade
  (geplant/manuell/Auto-Resume) hinweg befuellt. Regressionstest:
  `tests/backup_started_at_test.py`.

## 1.7.1 - 2026-07-20

### Behoben
- MQTT-Statustopic (`offsite_backup/state`) publiziert jetzt `backup_started_at`.
  Der Icinga-Check `check_offsite_backup` rechnete den STALLED-Age aus `last_run`
  (letzter FERTIGER Lauf) statt aus dem Start des AKTUELLEN Laufs und meldete
  dadurch waehrend jedes legitimen Laufs faelschlich `CRITICAL: STALLED >24h`
  (#1627). Zusammen mit dem Check-Plugin-Fix (nutzt `backup_started_at`,
  Fallback `last_run`) ist die Fehlklassifikation behoben.

## 1.7.0 - 2026-07-18

### Behoben / Neu
- **Offsite-Lauf schlug mit rc=1 fehl, sobald das Hetzner-Storage-Box-Snapshot-
  Limit erreicht war.** Der Daten-Transfer (rsync) war vollstaendig erfolgreich;
  nur der letzte Schritt `create_storagebox_snapshot` scheiterte, weil die Box
  (Plan bx31) `snapshot_limit=30` hat und bereits 30 Snapshots existierten. Das
  Add-on hatte bisher KEINE Retention – die woechentlichen `Snap_<Datum>`-Snapshots
  akkumulierten unbegrenzt (verstaerkt durch die in 1.4.1 behobene Auto-Resume-
  Schleife, die mehrere Snapshots/Tag erzeugte).
  Fix: Neue Snapshot-Retention. `backup_nas.sh` loescht vor dem Erstellen eines
  neuen Snapshots die aeltesten EIGENEN Snapshots (Beschreibung `Snap_...`), bis
  weniger als `offsite_snapshot_keep` uebrig sind, und wartet, bis die Loeschung
  wirkt. Fremde Snapshots (andere Beschreibung) werden nie angetastet.
- **Neue Option `offsite_snapshot_keep`** (Default `20`): maximale Zahl der vom
  Add-on gehaltenen Offsite-Snapshots. `0`/ungueltig = Auto-Loeschen deaktiviert.

## 1.6.0 - 2026-07-17

### Neu — Self-validating Offsite-Backup (Wissen #751)
- **Der Erfolgsstatus einer Offsite-Sicherung kommt jetzt aus einem Recovery-
  Smoke-Test, nicht mehr allein aus rc=0.** Nach jedem erfolgreichen Transfer
  startet das Add-on automatisch die BackupPC-Recovery-Umgebung, die die
  Offsite-Kopie verifiziert: (1) sind die erwarteten Hosts sichtbar, (2) sind die
  jüngsten Backup-Zeitpunkte plausibel, (3) lässt sich eine kleine Datei aus dem
  jüngsten Backup wiederherstellen (echter Durchstich Offsite→Pool→lesbar). Nur
  wenn ALLE drei grün sind → `success`; sonst `failed` mit Ursache. Während der
  Prüfung steht der Status auf `verifying`.
- **Neue Option `smoke_test_after_backup`** (Default `true`): schaltet den
  automatischen Post-Backup-Smoke ein/aus.
- Läuft die Recovery-Umgebung bereits (manuelle Nutzung), wird der Smoke
  übersprungen statt die Sitzung zu stören.

### Behoben
- **False-Positive `failed` nach erfolgreichem Lauf (Wissen #744).** Der HA-seitige
  Launcher (`backup.sh`) schrieb den Erfolgsstatus aus seinem eigenen Exit-Code —
  einem Proxy, der bei SSH-Pipe-Abriss / Container-Neustart fehlschlägt, obwohl der
  Lauf auf der NAS sauber weiterläuft. Diese widersprüchliche Statusquelle ist
  entfernt; autoritativ ist jetzt allein `api.py:_finalize_from_nas` (NAS-Exit-Code)
  plus der nachgelagerte Smoke-Test.

### Härtung (Wissen #747/#748)
- **Offsite-rsync des BackupPC-Pools maskiert das transiente `pending-delete`-
  Markerbit** (`--chmod=Fo-x`, nur auf dem Pool-Pfad). Das other-execute-Bit
  (S_IXOTH → Mode 0445) wechselt im Normalbetrieb ständig; mit `-p`+`-W` erzeugte
  jeder Wechsel einen Perm-Diff und damit CoW-Churn auf der Hetzner-Box (bis zum
  Box-Überlauf). Die Offsite-Kopie bekommt nun stets den kanonischen Pool-Mode
  0444; der Inhalt bleibt unverändert (BackupPC leitet die Marker selbst wieder ab),
  die Modes der übrigen Quellen bleiben 1:1.

### Behoben — Host-OOM auf HA-Pi (Wissen #1497)
- **Das Dashboard-Backend lud die gesamte `backup.log` in den RAM.** `api.py`
  `read_log()`/`read_finished_log()` nutzten `f.readlines()`, um nur die letzten
  N Zeilen zu liefern — bei einem unrotiert auf 372 MB gewachsenen Log blähte das
  den RSS auf ~2,6 GB und löste auf dem 3,7-GB-Pi einen globalen Kernel-OOM aus
  (killte `python3`). Ersetzt durch einen bounded Tail (`list(deque(f, maxlen=N))`)
  — konstanter Speicher unabhängig von der Dateigröße.
- **`backup.log` wird jetzt vor jedem Lauf hart auf 5 MiB begrenzt** (Size-Cap-
  Rotation in `backup.sh`). Die vollständige Historie je Lauf bleibt archiviert
  unter `/data/logs/runs/`; der Live-Mirror bleibt dauerhaft klein.
- **Auto-Resume stoppt bei permanentem Fehlerbild dauerhaft.** Bei einem
  permanenten Offsite-Fehler (z. B. Storagebox-Quota voll: `Disk quota exceeded`)
  wird ein PERSISTENTER Marker (`/data/permanent-fail`) gesetzt, der den
  automatischen 30-min-Resume unterbindet. Bisher lag der Versuchszähler nur im
  RAM — ein OOM-Neustart setzte ihn zurück, wodurch der 3-Versuche-Deckel nie
  griff und getaktete Volllast-/OOM-Läufe gegen die volle Quota liefen. Der
  Marker überlebt den Neustart und wird bei einem erfolgreichen Lauf oder einem
  manuellen/geplanten Start automatisch wieder aufgehoben.


## 1.4.1 - 2026-06-30

### Behoben
- **Endlose „stalled → Auto-Resume (Versuch 1/3)"-Schleife (False Positive).**
  Nach einem erfolgreichen Lauf löschte der Watcher das RunDir, doch die bereits
  beendete NAS-`screen`-Session blieb als „Dead" sichtbar; die Zustandssonde sah
  dann `screen=1 / RunDir=0 / exit=–` und stufte das als `stalled` ein → unnötiger
  Auto-Resume eines kompletten Voll-Backups. Da der Versuchszähler bei jedem
  Finalisieren genullt wird, lief das endlos (immer „Versuch 1/3"), 24/7.
  Fix: (1) `_classify_state` wertet screen/proc-lebt-aber-RunDir-weg als `idle`
  (Post-Finalize-Zombie), NICHT als `stalled`; ein ECHTER Hänger (RunDir vorhanden,
  `run.log` stale) wird unverändert als `stalled` erkannt. (2) `_finalize_from_nas`
  räumt die beendete `screen`-Session ab (`-X quit` + `-wipe`), damit keine
  „Dead"-Session zurückbleibt, die den nächsten geplanten Lauf blockieren könnte.
  Nebeneffekt behoben: `status.json` meldet nicht mehr fälschlich `failed`, während
  ein gesunder Lauf abgeschlossen wurde. Regressionstest: `tests/classify_state_test.py`.

## 1.4.0 - 2026-06-12

### Neu
- **Hänger-Erkennung + Auto-Resume.** Der Lauf-Status wird nicht mehr an der
  bloßen Existenz der NAS-`screen`-Session festgemacht (ein toter/idle screen ohne
  RunDir wurde sonst dauerhaft als „läuft" gemeldet), sondern an einer
  Zustandssonde aus `screen` + Prozess + RunDir + `exit_code` + `run.log`-Alter.
  Zustände: `running | stalled | crashed | finished | idle`.
- Hängt oder crasht ein Lauf, wird aufgeräumt (screen/Prozesse beendet, verwaiste
  `pre_rsync`-Snapshots gelöscht, RunDir entfernt) und nach Backoff (30 min)
  **automatisch wiederaufgenommen** — bis zu 3 Versuche.
- **Manueller Abbruch ≠ Crash:** „Abbrechen" setzt einen Marker
  (`/data/aborted-by-user`) → **keine** automatische Wiederaufnahme. Nur Crash/
  Hänger lösen Resume aus.
- Neue Option `auto_resume_backup` (Default `true`) zum globalen Abschalten der
  automatischen Wiederaufnahme.
- Dashboard-Fortschritt zeigt den neuen Zustand: „Hängt – Wiederaufnahme in
  ~N min (Versuch x/3)".

## 1.3.4 - 2026-05-30

### Behoben

- **„BackupPC starten" im Dashboard schlug fehl** mit `HTTP Error 400: Bad Request` (seit 2.1.0). Der Supervisor-`/options`-Endpoint ersetzt die Optionen vollständig und validiert gegen das ganze Schema — die Recovery verlangt seit 2.1.0 `offsite_path` und `backup_sources` als Pflichtfelder, der Start-Payload in `trigger_recovery()` reichte beide aber nicht mit (`Missing option 'offsite_path' / 'backup_sources'`). Beide werden jetzt aus den Offsite-Optionen durchgereicht — fixt den Start und spiegelt zugleich das Backup-Mapping 1:1 an die Recovery.

## 1.3.3 - 2026-05-30

### Behoben

- CI „Validate Add-on" wird wieder grün (schlug bei jedem Push fehl):
  - `squash: false` aus `build.yaml` entfernt — vom Supervisor (Docker Buildkit) nicht mehr unterstützt.
  - Deprecated Architekturen `armhf`/`armv7` aus `build.yaml` (`build_from`) und `config.yaml` (`arch`) entfernt — seit HA 2025.12 nicht mehr unterstützt. Bleibt `aarch64` (Raspberry Pi 4) + `amd64`.
  - `ingress_port: 8099` aus `config.yaml` entfernt — entspricht dem Default, der Linter beanstandet redundante Defaults. Verhalten unverändert.
- ShellCheck-Warnungen in `scripts/` beseitigt: ungenutzte `body`-Variable entfernt, `local desc` von der Zuweisung getrennt (SC2155), die zwei bewusst client-seitig expandierenden Heredocs in `backup.sh` mit `# shellcheck disable=SC2087` annotiert.

## 1.3.2 - 2026-05-30

### Geändert

- `backup_sources`-Schema umsortiert: `dest` steht jetzt an erster Stelle. Die HA-Options-UI nutzt das erste Feld als Zeilen-Titel — bisher war das `dataset`, das nur die ZFS-Snapshot-Quelle füllt, sodass die vier `path`-basierten Einträge ohne Titel angezeigt wurden. `dest` ist Pflichtfeld und in jedem Eintrag gesetzt → jede Zeile zeigt nun ihren Ziel-Pfad. Rein kosmetisch, keine Verhaltensänderung (Skripte lesen Felder per Name).

## 1.3.1 - 2026-05-30

### Geändert

- **Fortschrittsanzeige an `backup_sources` angepasst.** Die alten festen Phasen-Muster (`rsync Docker Config (3/3)`, `BackupPC Pool (1/3)`, `Erstelle Hetzner Snapshot`) matchten nach dem 1.3.0-Umbau nicht mehr. `get_progress()` ermittelt den Stand jetzt serverseitig aus dem laufenden NAS-`run.log`:
  - **Quelle X/N** aus dem neuen `Quelle i/NUM_SRC: dest`-Marker im Treiber-Loop.
  - **Pool-%** aus `N Shards zu übertragen` + Zählung der neuen `Shard fertig: <shard>`-Marker (ab der letzten Kopfzeile, damit kein begrenztes Tail-Fenster nötig ist). Beispiel: `Quelle 1/5 · ZPool/BackupPC · Pool 75/159 (47%)`.
  - **Offsite-Snapshot-%** aus `Snapshot-Status: … (NN%)`, danach `Fertig`.
- Ein zusätzlicher, 8 s gecachter NAS-Aufruf (forced `bash -s`) berechnet die kompakte Statuszeile — keine großen Logs werden übertragen.

## 1.3.0 - 2026-05-30

### Hinzugefügt
- **Frei konfigurierbare Backup-Quellen (`backup_sources`).** Die bisher fest verdrahteten Mountpoints (ZFS-Pool + Docker-Verzeichnisse) sind jetzt eine Liste in der Add-on-Konfiguration. Jeder Eintrag hat `dataset`/`path` (Quelle), `dest` (Zielpfad relativ zu `offsite_path` auf Hetzner), `snapshot` (ZFS-Snapshot ja/nein, pro Quelle), `parallel` (sharded rsync), sowie `recovery`/`container_mount`/`recovery_clean` für die Recovery-Umgebung. Die mitgelieferten Defaults reproduzieren exakt das bisherige Verhalten (Parität).
- `offsite_path` (Wurzel auf der Storage Box, Default `/home`) und `snapshot_prefix` (Default `pre_rsync`) als eigene Optionen.

### Geändert
- `backup_nas.sh`: Die fest codierten Snapshot-/rsync-Blöcke sind durch eine Schleife über `backup_sources` ersetzt. Einzeldatei-Quellen (z. B. `ssh_config`) werden erkannt und ohne `--delete*` übertragen.
- `backup.sh`: reicht `backup_sources` (base64), `offsite_path` und `snapshot_prefix` an die NAS-Session weiter.

## 1.2.49 - 2026-05-29

### Behoben
- **Erfolgreiche Backups wurden fälschlich als „failed" markiert.** Ursache (jetzt dank des persistenten Log-Archivs aus 1.2.48 sichtbar): `backup_nas.sh:293` rief `unset OFFSITE_TOKEN_LOCAL` auf, obwohl die Variable in Zeile 87 `readonly` ist — das schlägt fehl und beendet das Skript unter `set -euo pipefail` mit rc=1, obwohl alle Schritte (159 Shards, ZFS-Snapshot-Cleanup, Docker-Dirs, Hetzner-Offsite-Snapshot) erfolgreich waren. Die redundante `unset`-Zeile entfernt (der Prozess endet ohnehin unmittelbar danach, die Variable verschwindet mit ihm).

## 1.2.48 - 2026-05-29

### Hinzugefügt
- **Vollständiges run.log wird nach Abschluss persistent auf hassio archiviert** (`/data/logs/runs/backup-<zeitstempel>.log`, mit Status-/rc-Header; rotierend, letzte 20 Läufe). Bisher lag das NAS-Log nur im tmpfs (`/dev/shm`) und ging beim Aufräumen verloren — fiel mitten im Lauf der Launcher aus (Container-Neustart), war ein fehlgeschlagener Lauf nicht mehr nachvollziehbar.

### Geändert
- `api.py`: `_finalize_from_nas` ist jetzt alleiniger Abschluss-Besitzer und holt das **vollständige run.log von der NAS, BEVOR** das tmpfs-RunDir gelöscht wird. Schlägt der Abruf fehl (NAS kurz nicht erreichbar), bleibt das RunDir stehen und der Watcher versucht es bei den nächsten Ticks erneut, statt das Log zu verwerfen.
- `api.py`: Die Idle-Logansicht (`/api/log`, Dashboard) zeigt jetzt das vollständige archivierte Log des letzten Laufs (`read_finished_log`) statt des evtl. abgeschnittenen Live-Spiegels `backup.log`.
- `backup.sh`: löscht das RunDir nicht mehr selbst — das übernimmt der Finalizer nach dem Log-Abruf. Dadurch wird das Log auch dann gesichert, wenn dieser Launcher mitten im Lauf stirbt.

## 1.2.47 - 2026-05-29

### Hinzugefügt
- `api.py`: NAS-Watcher-Thread (`_nas_watch_loop`/`_finalize_from_nas`). Endet die screen-Session auf der NAS, während der lokale Launcher nicht mehr läuft (z. B. Container-Neustart mitten im Lauf), liest der Watcher den Exit-Code aus dem RunDir, schreibt `status.json` nach und räumt das tmpfs-RunDir auf. Schließt die letzte Lücke der Neustart-Resilienz: ein Lauf wird auch dann korrekt abgeschlossen, wenn das Add-on während des Backups neu startet.

## 1.2.46 - 2026-05-29

### Behoben
- Status/Abbruch/Aufräumen funktionierten nach dem Umbau auf 1.2.44 nicht: Der Storage-Key ist in `authorized_keys` der NAS auf `command="bash -s"` festgenagelt (forced command), wodurch Argument-Befehle (`ssh nas "screen -ls …"`) ignoriert werden und das erzwungene `bash -s` nur leeres stdin liest (rc=0, keine Ausgabe). `is_backup_running()` zeigte dadurch dauerhaft „kein Backup". Alle NAS-Befehle (`_nas_ssh`, Exit-Code-Abruf und Aufräumen in `backup.sh`) werden jetzt über stdin an `bash -s` gepipt. Der Backup-Lauf selbst war nie betroffen (Launcher/Log-Tail nutzten bereits `bash -s` per stdin).

## 1.2.44 - 2026-05-29

### Geändert
- **Architektur: Backup läuft jetzt in einer detached `screen`-Session AUF DER NAS** statt direkt an der SSH-Pipe vom HA-Add-on. Damit überleben Läufe Add-on-/Container-Neustarts und Netzwerkprobleme zwischen RPi und NAS — die SSH-Pipe spiegelt nur noch das Log, das Backup selbst ist davon entkoppelt. Das beseitigt die Hauptursache verwaister rsync-Prozesse (reparented auf init), die den `pre_rsync`-Snapshot blockierten.
- **Offsite-Auth nur noch im RAM der NAS** (`nas_bootstrap.sh`): in der screen-Session wird ein `ssh-agent` gestartet, der private Offsite-Key per stdin (nie als Argument → nicht in `ps`) nach tmpfs (`/dev/shm`) übertragen, in den Agent geladen und die Datei sofort geschreddert. `SSH_AUTH_SOCK` und `OFFSITE_API_TOKEN` werden als Umgebungsvariablen an die rsync-/ssh-Kindprozesse vererbt. Kein Geheimnis landet je auf der NAS-Platte.

### Hinzugefügt
- `nas_bootstrap.sh`: Bootstrap, der in der screen-Session die RAM-only-Auth aufsetzt und `backup_nas.sh` ausführt; schreibt den Exit-Code nach `/dev/shm/offsite-backup/exit_code`.

### Behoben
- `api.py`: `is_backup_running()`/`abort_backup()` fragen jetzt die screen-Session auf der NAS als Quelle der Wahrheit ab (gecacht, SSH via Storage-Key), mit lokaler Lock-Datei als Rückfallebene wenn die NAS nicht erreichbar ist. Abbruch beendet die screen-Session und killt verwaiste rsync-Prozesse auf der NAS. `/api/log` holt das Log während eines Laufs direkt von der NAS.
- `backup_nas.sh`: `kill_stale_backup_procs` brach unter `set -e`/`pipefail` ab, wenn ein bereits beendeter Prozess (Erfolgsfall nach SIGTERM) den `[[ -d /proc/$p ]]`-Test fehlschlagen ließ. Schleifen jetzt mit `|| true` und `return 0` abgesichert.

## 1.2.43 - 2026-05-29

### Geändert
- `backup_nas.sh`: `--no-inc-recursive` entfernt. Auf der NAS wurde verifiziert, dass BackupPC v4 keine FS-Hardlinks nutzt (`nlink=1` überall) — der einzige Vorteil des Flags (vollständige Hardlink-Erkennung) ist damit gegenstandslos. Inkrementelle Rekursion (Default) startet den Transfer sofort beim Scannen statt erst nach komplettem Dateilisten-Aufbau je Shard und braucht deutlich weniger RAM.

## 1.2.42 - 2026-05-29

### Hinzugefügt
- `backup_nas.sh`: Paralleler Pool-Transfer. Der BackupPC-Pool wird in Shards (Verzeichnisse auf Tiefe 2: `cpool/<hex>`, `pc/<host>`) aufgeteilt und mit konfigurierbar `RSYNC_PARALLEL_JOBS` (Default 6) gleichzeitigen rsync-Streams übertragen. Jeder Stream nutzt eine eigene SSH-Verbindung (`SSH_CMD_NOCTL`, kein gemeinsamer ControlMaster) für eigenes Congestion-Window + parallele Verschlüsselung. Vorab ein Struktur-Pass (Tiefe ≤2) für Top-Level-Dateien, Verzeichnisgerüst und `--delete` verwaister Einträge.
- `backup_nas.sh`: `kill_stale_backup_procs` beendet vor dem Snapshot-Cleanup verwaiste rsync/ssh-Prozesse früherer Läufe (z. B. nach abgebrochener SSH-Pipe), die den `pre_rsync`-Snapshot blockieren würden.

### Geändert
- `backup_nas.sh`: rsync nutzt jetzt `--whole-file` (`-W`). cpool-Dateien sind unveränderliche, inhaltsadressierte Chunks → der Delta-Algorithmus bringt nichts, kostet aber CPU/IO; `-W` überträgt geänderte Dateien direkt komplett.

### Hinweis
- Sharding ist verlustfrei: BackupPC v4 nutzt keine FS-Hardlinks (Pool inhaltsadressiert, pc/-Bäume via Referenzzählung), verifiziert auf der NAS (alle Stichproben `nlink=1`). Die parallele Offsite-Kopie ist strukturell identisch zur Einzel-rsync-Kopie und über die Recovery-Umgebung lesbar.

## 1.2.41 - 2026-05-29

### Behoben
- Dashboard war komplett leer: `abortBackup()` enthielt im `confirm()`-Text echte Zeilenumbrüche (`\n\n` im Python-Triple-Quote-String wurde zu echten Newlines), was den JS-String über mehrere Zeilen brach → Syntaxfehler → gesamter `<script>`-Block wurde nicht ausgeführt, kein `loadStatus()`/`loadLog()`. Newlines jetzt als `\\n` escaped, sodass im ausgelieferten JS echte `\n`-Escape-Sequenzen stehen.

## 1.2.40 - 2026-05-29

### Behoben
- `loadStatus()`: null-Checks für alle neuen Element-IDs (`backup-running-row`, `start-btn`, `abort-btn`) — verhindert TypeError wenn Browser eine gecachte ältere HTML-Version hat
- Fehler in `loadStatus()` werden jetzt mit Kontext ins Console-Log geschrieben

## 1.2.39 - 2026-05-29

### Hinzugefügt
- Dashboard: "Läuft seit"-Zeile mit Spinner und Fortschritt sichtbar wenn Backup aktiv
- Dashboard: "Backup abbrechen"-Button (rot) erscheint während eines laufenden Backups, ersetzt den Start-Button
- `POST /api/backup/abort` Endpoint: beendet den laufenden Backup-Prozess (SSH zur NAS)

## 1.2.38 - 2026-05-28

### Behoben
- `backup_nas.sh`: `zfs destroy` bei "dataset is busy" bricht nicht mehr den Backup-Lauf ab
- Neue Funktion `zfs_destroy_retry`: 3 Versuche mit 30s Pause, dann `zfs destroy -d` (deferred) als Fallback
- Snapshot-Diagnose im Log: vorhandene pre_rsync-Snapshots (inkl. defer_destroy-Status) werden zu Beginn aufgelistet

## 1.2.37 - 2026-05-28

### Geändert
- SSH-Key-Karte aus Dashboard entfernt — Keys werden nur noch in der HA Add-on-Konfiguration gesetzt
- `POST /api/options` Endpunkt entfernt (nicht mehr benötigt)
- Recovery-Slug-Erkennung läuft jetzt im Hintergrund-Thread → HTTP-Server startet sofort, kein 10-Sekunden-Block beim Add-on-Start

## 1.2.36 - 2026-05-28

### Geändert
- Snapshot-Auswahl aus Dashboard entfernt — Hetzner API-Snapshots sind per SFTP nicht zugänglich, Recovery läuft immer im Live-Modus

## 1.2.35 - 2026-05-28

### Geändert
- `RECOVERY_ADDON_SLUG` wird jetzt dynamisch via Supervisor API ermittelt — funktioniert sowohl mit lokalen Add-ons als auch mit GitHub-Repository-Installationen

## 1.2.34 - 2026-05-28

### Geändert
- `RECOVERY_ADDON_SLUG` und `RECOVERY_STATUS_URL` auf `local_backuppc_recovery` / `local-backuppc-recovery` aktualisiert (Add-ons jetzt als lokale Add-ons installiert statt aus GitHub-Repository)

## 1.2.33 - 2026-05-28

### Geändert
- Dashboard: SSH-Key-Eingabe als mehrzeilige Textareas (Karte 3 "SSH Keys")
- Keys werden mit `\n`-Kodierung gespeichert (HA-Kompatibilität) — `printf '%b\n'` in run.sh konvertiert korrekt zurück
- Neuer POST `/api/options` Endpoint: aktualisiert `ssh_key_storage`/`ssh_key_offsite` via Supervisor API

## 1.2.32 - 2026-05-28

### Geändert
- Dashboard neu strukturiert: 3 Karten statt 4 (Status, BackupPC Recovery Umgebung, Log)
- "BackupPC Umgebung" + "Hetzner Snapshots" zu "BackupPC Recovery Umgebung" zusammengeführt
- Snapshot-Auswahl: Radio-Buttons statt Dropdown + separater Snapshot-Tabelle
- "Live-Daten (aktuell)" als erste Radio-Option
- Snapshots aktualisieren: kleines ↻-Icon oben rechts im Karten-Header
- Log aktualisieren: kleines ↻-Icon oben rechts im Log-Karten-Header (weg aus Status)
- BackupPC-UI-Link öffnet direkt `/BackupPC_Admin` (korrekter Port 8080)

## 1.2.31 - 2026-05-27

### Geändert
- Optionsnamen rollen-basiert umbenannt (weg von Gerätetyp/Hersteller):
  - `nas_host` → `zfs_storage_host`, `nas_user` → `zfs_storage_user`
  - `hetzner_user/host/port/box_id/token` → `offsite_user/host/port/box_id/token`
  - `ssh_key_nas` → `ssh_key_storage`, `ssh_key_hetzner` → `ssh_key_offsite`
- Tote Optionen `recovery_target` und `ssh_key_recovery` entfernt
- Interne Variablen (`NAS_*`, `TARGET_*`, `HETZNER_*`) entsprechend angepasst
- Secret-Dateien: `id_ed25519_nas` → `id_ed25519_storage`, `id_ed25519_hetzner` → `id_ed25519_offsite`, `hetzner_token` → `offsite_token`

## 1.2.30 - 2026-05-27

### Geändert
- Log-Button "Log aktualisieren" zeigt jetzt Toast-Bestätigung "Log aktualisiert" nach erfolgreichem Refresh
- Log-Bereich scrollt automatisch nach unten wenn man am Ende war (Auto-Scroll während Backup)

## 1.2.29 - 2026-05-27

### Behoben
- `_write_secret` nutzt jetzt `printf '%b\n'` statt `printf '%b'` — Command-Substitution `$()` schneidet abschließenden Zeilenumbruch ab, wodurch libcrypto den SSH-Key ablehnte (`error in libcrypto`)
- `crontab /etc/cron.d/offsite-backup` entfernt — Zeile installierte Cron-Eintrag doppelt als User-Crontab ohne User-Feld, was dazu führte dass `root` als Kommando interpretiert wurde (`/bin/sh: 1: root: not found`)

## 1.2.28 - 2026-05-27

### Geändert
- `backuppc_port` Default von 8900 → **8080** (BackupPC Recovery v2.0 läuft jetzt auf Port 8080)
- Hinweis: Wer bereits `backuppc_port: 8900` konfiguriert hat, muss das in den Add-on-Optionen auf 8080 ändern

## 1.2.27 - 2026-05-27

### Behoben
- `run.sh` Shebang auf `#!/usr/bin/with-contenv bash` geändert — s6-overlay v3 lädt Docker-Umgebungsvariablen (SUPERVISOR_TOKEN etc.) nur wenn `with-contenv` verwendet wird; ohne es waren keine Supervisor-Variablen im Prozess verfügbar

## 1.2.23 - 2026-05-27

### Behoben
- `hassio_api: true` ergänzt (war in v1.2.20 entfernt worden) — ohne dieses Flag injiziert der Supervisor keinen SUPERVISOR_TOKEN, auch wenn `hassio_role: manager` gesetzt ist

## 1.2.22 - 2026-05-27

### Geändert
- BackupPC-Steuerung nutzt jetzt SUPERVISOR_TOKEN direkt (`hassio_role: manager`) mit `http://supervisor/` — LLAT hatte keine Berechtigung für Supervisor-API
- `ha_token`-Option entfernt (nicht mehr benötigt)
- `backuppc_port` (Standard: 8900) konfigurierbar — steuert die URL des "BackupPC UI öffnen"-Buttons
- Dashboard: "BackupPC UI öffnen"-Button erscheint wenn BackupPC läuft (öffnet neues Tab)
- `/api/options` gibt keine sensiblen Felder mehr zurück (SSH-Keys, Tokens, MQTT-Passwort)

## 1.2.21 - 2026-05-27

### Behoben
- Port 8123 in HA-API-URL ergänzt (`http://homeassistant:8123/api/hassio/`) — Port 80 lieferte 404

## 1.2.20 - 2026-05-27

### Geändert
- BackupPC-Steuerung nutzt jetzt direkt einen HA Long-Lived Access Token (`ha_token`) — kein SUPERVISOR_TOKEN mehr
- `homeassistant_api: true` statt `hassio_api`; Supervisor API via `http://homeassistant/api/hassio/`

## 1.2.18 - 2026-05-27

### Behoben
- `hassio_role: manager` ergänzt — nur damit injiziert der Supervisor `SUPERVISOR_TOKEN` in den Container (mit `default`-Rolle wurde der Token nicht gesetzt, BackupPC starten/beenden schlug fehl)

## 1.2.12 - 2026-05-27

### Behoben
- `HASSIO_TOKEN` als Fallback für ältere HA-Versionen ergänzt (war vorher nur `SUPERVISOR_TOKEN`)
- Startup-Log zeigt ob Supervisor-Token verfügbar ist

## 1.2.11 - 2026-05-27

### Geändert
- Zeitangaben (Letzter Lauf, Nächster Backup, Snapshots) in lesbares deutsches Format `27.05.2026, 20:00` umgewandelt — Zeitzone des Browsers wird automatisch berücksichtigt
- Snapshots chronologisch sortiert (neuester zuerst), auch im Dropdown

## 1.2.10 - 2026-05-27

### Geändert
- Hetzner Snapshots werden beim Seitenaufruf automatisch geladen
- Button umbenannt zu "Snapshots aktualisieren"

## 1.2.9 - 2026-05-27

### Behoben
- Dashboard JavaScript und CSS komplett defekt wegen Python-Format-String-Escaping (`{{`/`}}` nie aufgelöst → JS-Syntaxfehler → kein einziger API-Call lief)
- Fix: DASHBOARD_HTML nutzt jetzt normale `{`/`}` statt Python-Format-Escaping

## 1.2.8 - 2026-05-27

### Behoben
- Dashboard-Basis-Pfad wird jetzt vom Server via `X-Ingress-Path`-Header injiziert (statt `window.location.pathname`) — behebt leere Werte im HA App-WebView und im Browser

## 1.2.7 - 2026-05-27

### Hinzugefügt
- Snapshot-Auswahl direkt im Dashboard: Dropdown "Datenquelle" im BackupPC-Umgebung-Card; wird beim Laden der Hetzner-Snapshots automatisch befüllt
- "BackupPC starten" übergibt die Auswahl per Supervisor API an backuppc-recovery (inkl. Hetzner-Zugangsdaten) — keine separate Konfiguration in backuppc-recovery nötig
- Bestätigungsdialog zeigt gewählte Datenquelle an

## 1.2.6 - 2026-05-27

### Behoben
- `Cache-Control: no-store` auf HTML-Antwort — Browser/App cached die Seite nicht mehr
- `_normalize_path()` matcht API-Routen jetzt als exaktes Suffix statt `/api/`-Split (korrekt auch wenn Ingress-Pfad selbst `/api/` enthält)

## 1.2.5 - 2026-05-27

### Behoben
- Dashboard: Alle API-Aufrufe schlugen fehl wenn `INGRESS_PATH` nicht gesetzt war (fetch-Basis dynamisch aus `window.location` abgeleitet, Server-Routing via `_normalize_path()` robust gemacht)
- Dashboard: "Snapshots laden" in den Hetzner-Snapshots-Abschnitt verschoben

### Geändert
- "Recovery (BackupPC)" → "BackupPC Umgebung" (Karte, Status-Zeile, Buttons, Dialoge)

## 1.2.4 - 2026-05-27

### Geändert
- Recovery-Steuerung nutzt jetzt Supervisor API (`/addons/3e98a749_backuppc_recovery/start|stop`) statt lokalem Shell-Script
- Recovery-Status wird direkt vom Supervisor abgefragt (kein Lock-File mehr)
- `hassio_api: true` ergänzt, damit der Supervisor-Endpunkt erreichbar ist

## 1.2.3 - 2026-05-27

### Behoben
- AppArmor deaktiviert (`apparmor: false`) — blockierte SSHFS-Mount für Recovery

## 1.2.2 - 2026-05-27

### Behoben
- `SYS_ADMIN` Capability ergänzt — ermöglicht SSHFS-Mount für Recovery

## 1.2.1 - 2026-05-27

### Behoben
- `next_run` Zeitstempel jetzt mit Zeitzone (ISO 8601) — behebt "unbekannt" in HA timestamp-Sensor

## 1.2.0 - 2026-05-27

### Hinzugefügt
- Externe MQTT-Verbindung konfigurierbar (`mqtt_host`, `mqtt_port`, `mqtt_user`, `mqtt_password`)
- MQTT-Credentials aus Add-on-Optionen haben Vorrang vor Supervisor-Discovery

## 1.1.0 - 2026-05-27

### Hinzugefügt
- SSH-Keys und Hetzner-Token als `password`-Felder in der Add-on-Konfiguration
- `run.sh` schreibt Secrets beim Start als Dateien nach `/data/secrets/`
- MQTT Auto-Discovery: Sensoren, Binary-Sensoren, Button und Switch für Home Assistant
- `next_run` Berechnung via `croniter` (nächste geplante Ausführung)
- Fortschrittsanzeige via Log-Parsing (`ZFS Snapshot`, `rsync BackupPC Pool (1/3)` etc.)
- GitHub Actions: Add-on-Linter und ShellCheck

### Geändert
- `repository.yaml`: Korrektes Format (`name`, `url`, `maintainer`)
- `config.yaml`: Schema bereinigt, ungültiges `map: ssl:false` entfernt

## 1.0.0 - 2026-05-27

### Erstveröffentlichung
- Offsite Backup via rsync + ZFS Snapshot → Hetzner Storage Box
- Hetzner API Snapshot nach jedem Backup
- BackupPC Recovery lokal (Docker-Socket) oder remote (SSH)
- Web-Dashboard mit Status, Log und Snapshot-Übersicht
- Cron-Scheduler konfigurierbar
- Loki-Logging optional
