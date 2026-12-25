# Offsite Backup – Dokumentation

[English](DOCS.md) | **Deutsch**

## Übersicht

Das Add-on läuft auf Home Assistant und steuert den wöchentlichen Offsite-Backup des NAS auf die Hetzner Storage Box. Es verbindet sich per SSH zur NAS und führt dort `backup_nas.sh` aus, das einen ZFS-Snapshot erstellt und per rsync nach Hetzner überträgt.

**Was dieses Add-on macht:**
- Automatischer Backup nach Zeitplan (Cron) oder manuell via Dashboard
- ZFS-Snapshot auf der NAS → rsync zum Hetzner-Account mit Retry-Logik
- Hetzner Storage Box Snapshot per API nach erfolgreichem Backup
- Web-Dashboard mit Status, Log und Snapshot-Übersicht
- BackupPC Recovery Add-on starten/stoppen direkt aus dem Dashboard
- MQTT-Sensoren für HA-Integration (Status, Zeitstempel, Fortschritt)

---

## 1. Voraussetzungen

### ZFS-Storage-Setup

Der ZFS-Storage-Host (auf den das Add-on per SSH verbindet) muss folgendes haben:

- ZFS-Pool `ZPool` mit Dataset `ZPool/BackupPC` (BackupPC-Daten)
- Optional: `/ZPool/Docker/backuppc/` und `/ZPool/Docker/_DockerCreate/` (Docker-Config)
- SSH-Server auf Port 22 (Standard)
- `rsync`, `openssh-client`, `jq`, `zfsutils-linux` installiert (wird vom Skript geprüft/nachinstalliert)

### Hetzner Storage Box

- SSH-Zugang mit Ed25519-Key aktiv
- Port 23 (Standard für Hetzner Storage Boxes)
- Zieldirektorie: `/home/ZPool/BackupPC/` und `/home/ZPool/Docker/`

### SSH-Key auf dem ZFS-Storage-Host eintragen

Den **Public Key** von `ssh_key_storage` in `/root/.ssh/authorized_keys` des ZFS-Storage-Hosts eintragen:

```
command="bash -s",no-pty,no-port-forwarding,no-X11-forwarding ssh-ed25519 AAAA... hassio-offsite-backup
```

Den Public Key erzeugt man aus dem privaten Key:
```bash
ssh-keygen -y -f id_ed25519_storage
```

---

## 2. Konfiguration

Alle Felder werden in der HA-Oberfläche unter **Add-on → Konfiguration** eingetragen.

### Pflichtfelder

| Feld | Beschreibung | Beispiel |
|------|-------------|---------|
| `zfs_storage_host` | Hostname oder IP des ZFS-Storage-Hosts | `nas.example.local` |
| `zfs_storage_user` | SSH-Benutzer auf dem ZFS-Storage-Host | `root` |
| `offsite_user` | Offsite Storage Box Benutzername | `u123456` |
| `offsite_host` | Offsite Storage Box Hostname | `u123456.your-storagebox.de` |
| `offsite_port` | SSH-Port der Storage Box | `23` |
| `offsite_box_id` | Numerische Storage Box ID | `123456` |
| `backup_schedule` | Cron-Ausdruck (Container-Zeit = UTC) | `0 18 * * 3` |
| `ssh_key_storage` | Privater SSH-Key für ZFS-Storage-Verbindung | (mehrzeilig) |
| `ssh_key_offsite` | Privater SSH-Key für Offsite Storage Box | (mehrzeilig) |
| `offsite_token` | Offsite Storage API Token | `hGsX7...` |

> **Achtung Zeitzone:** Der Container läuft in UTC. `0 18 * * 3` entspricht Mittwoch 20:00 CEST (UTC+2). Cron-Zeit entsprechend anpassen.

### Optionale Felder

| Feld | Beschreibung | Standard |
|------|-------------|---------|
| `loki_url` | Loki Push-URL für Remote-Logging | leer (deaktiviert) |
| `backuppc_port` | Port des BackupPC Recovery Add-ons | `8080` |
| `mqtt_host` | MQTT-Broker IP/Hostname | leer |
| `mqtt_port` | MQTT-Broker Port | `1883` |
| `mqtt_user` | MQTT-Benutzer | leer |
| `mqtt_password` | MQTT-Passwort | leer |
| `backuppc_container_name` | Docker-Container von BackupPC (Rückholung stoppt/startet ihn) | `backuppc` |
| `backuppc_lxc_vmid` | LXC, in dem dieser Docker läuft (0 = Docker direkt auf dem ZFS-Host) | `0` |
| `pbs_lxc_vmid` | PBS-Container (Rückholung des Datastores stoppt/startet den PBS darin) | `901` |
| `pbs_datastore` | Name des PBS-Datastores (Funktionstest nach der Rückholung) | `NAS` |
| `pbs_lxc_os_storage` | Storage für die Root-Disk eines neu angelegten PBS-Containers | `local-lvm` |
| `pbs_lxc_hetzner_dump_path` | vzdump-Ablage (Pfad wie auf der Storage Box) | `ZPool/VMGuest/VMBackup/dump` |

### SSH-Keys eintragen

SSH-Keys (`ssh_key_storage`, `ssh_key_offsite`) werden als `password`-Felder eingetragen (in der HA-UI mit `*` maskiert). Zwei Formate werden akzeptiert:

**Mehrzeilig** (direkt einfügen mit Enter):
```
-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEA...
-----END OPENSSH PRIVATE KEY-----
```

**Einzeilig** (mit `\n` als Zeilentrennzeichen):
```
-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEA...\n-----END OPENSSH PRIVATE KEY-----\n
```

---

## 3. Web-Dashboard

Das Dashboard ist über den HA-Sidebar-Eintrag "Offsite Backup" erreichbar (Ingress auf Port 8099).

### Status-Karte
- **Letzter Lauf:** Zeitstempel des letzten Backup-Starts
- **Ergebnis:** `success` (grün), `failed` (rot), `unbekannt`
- **NAS:** Aktuell konfigurierter NAS-Host
- **Zeitplan:** Cron-Ausdruck
- **Nächster Backup:** Berechnete nächste Ausführungszeit
- **BackupPC:** Ob die Recovery-Umgebung läuft

### Aktionen
- **Backup jetzt starten:** Manueller Backup-Start (mit Bestätigungsdialog)
- **Log aktualisieren:** Log-Bereich sofort neu laden (Toast-Bestätigung + Auto-Scroll)

### BackupPC Umgebung-Karte
- **Datenquelle:** Dropdown für Live-Daten oder Hetzner-Snapshot
- **BackupPC starten:** Startet das Recovery Add-on mit den gewählten Daten
- **BackupPC beenden:** Stoppt das Recovery Add-on
- **BackupPC UI öffnen:** Öffnet `http://<HA-IP>:8080` in neuem Tab (nur wenn aktiv)

### Hetzner Snapshots-Karte
- Listet alle Snapshots der Storage Box (Name, Datum, Beschreibung)
- Snapshots können direkt im Dropdown der BackupPC-Karte ausgewählt werden

### Log-Karte
- Zeigt die letzten 100 Zeilen des Backup-Logs
- Aktualisiert automatisch alle 30 Sekunden
- Scrollt automatisch nach unten wenn man am Ende war

### Offsite zurückholen-Karte

Holt gesicherte Daten von der Storage Box zurück. Die Arbeit läuft wie das Backup
losgelöst auf dem ZFS-Host (screen-Session `offsite-restore`, Offsite-Key nur im
RAM), mit Fortschritt, Protokoll und Fortsetzung nach Unterbrechung.

1. **Stand** wählen: aktueller Stand oder ein Storage-Box-Snapshot.
2. **Quellen** wählen (aus `backup_sources`).
3. **Ziel** wählen und **Vorschau** prüfen:
   - **Nebenablage** – neues Dataset `<pool>/OffsiteRestore/<id>`; am Bestand ändert
     sich nichts, keine Dienste betroffen. Zum Prüfen, für einzelne Dateien oder als
     Zwischenschritt vor dem Umschalten.
   - **Originalort** – Bestätigung mit `ÜBERSCHREIBEN`. Ablauf: Backup-Sperre setzen →
     betroffene Dienste stoppen und prüfen → Sicherungs-Snapshot `@pre_restore_<id>`
     jedes betroffenen Datasets → Übertragung als exakter Spiegel (`--delete`) →
     Dienste starten und prüfen → Sperre aufheben.

Danach erscheint die Rückholung in der Liste mit den passenden Schritten:
**Fortsetzen** (nach Fehler/Abbruch), **Umschalten** (vollständige Nebenablage an den
Originalort, Bestätigung `UMSCHALTEN`), **Zurückrollen** (Stand vor der Rückholung aus
dem Sicherungs-Snapshot, `ZURÜCKROLLEN`), **Aufräumen** (Nebenablage und
Sicherungs-Snapshots löschen, `LÖSCHEN`) und **Sperre aufheben** (`FREIGEBEN`).

Sicherheitsregeln:
- Kein Backup während einer Rückholung. Solange eine Rückholung an den Originalort
  nicht vollständig ist, bleibt das Offsite-Backup gesperrt – sonst würde ein Lauf
  den halben Stand zur Storage Box spiegeln. Fortsetzen oder zurückrollen hebt die
  Sperre auf; „Sperre aufheben" nur, wenn der jetzige Stand bewusst übernommen wird.
- Ein vorhandener Sicherungs-Snapshot wird nie ersetzt (auch nicht beim Fortsetzen).
- Unter dem Ziel dürfen keine weiteren Datasets hängen; Ziele dürfen sich nicht überlappen.
- Läuft ein Dienst vorher nicht, bleibt er aus (kein Funktionstest). Lässt sich der
  Zustand eines Dienstes nicht feststellen, startet nichts.
- Funktionstests: BackupPC antwortet auf `BackupPC_serverMesg status info`; PBS kennt
  den Datastore, sieht Sicherungen, und die kleinste Sicherung besteht eine Prüfung (verify).
- Ein Ort, den es vor der Rückholung nicht gab, bleibt beim Zurückrollen stehen
  (wird gemeldet).

Eigentümer: Die Storage Box speichert keine fremden Eigentümer, alles kommt mit
der uid/gid des Box-Benutzers zurück. Die Rückholung übergibt diese Dateien danach
dem Eigentümer der Quelle: `owner: "uid:gid"` je Eintrag in `backup_sources`
(empfohlen, gilt auch nach Totalverlust), sonst dem heutigen Eigentümer des Ziels.
Bei gemischten Eigentümern in einer Quelle gilt danach einer für alle.

Dienste werden so zugeordnet: Quellen mit `recovery: topdir/import` gehören zu
BackupPC (`backuppc_container_name`, bei Docker in einem LXC zusätzlich
`backuppc_lxc_vmid`); Quellen, die der PBS-Container (`pbs_lxc_vmid`) einbindet,
gehören zum PBS (`pbs_datastore`).

### PBS-Server wiederherstellen-Karte

Legt den PBS-Container aus einer vzdump-Datei neu an, die auf dem ZFS-Host liegt
(Ablage: `pbs_lxc_hetzner_dump_path`, Pfad wie auf der Storage Box). Nur auf eine
freie VMID (clusterweit geprüft, kein `--force`). Läuft der ursprüngliche PBS
(`pbs_lxc_vmid`) noch, wird der neue Container angelegt, aber nicht gestartet –
gleiche IP und gleicher Datastore.

### PBS-Prüfumgebung-Karte

Ein vorübergehender PBS, der auf der **Offsite-Kopie** des Datenspeichers arbeitet –
zum Prüfen, ob die Kopie vollständig und lesbar ist, und um einzelne Gäste daraus
wiederherzustellen, ohne den echten PBS anzufassen.

1. Unter **Offsite zurückholen** den PBS-Datenspeicher (z. B. `ZPool/PBS/NAS`) in eine
   **Nebenablage** holen – aktueller Stand oder ein Storage-Box-Snapshot.
2. **Prüfumgebung starten**: Container 9901 entsteht aus der neuesten vzdump-Sicherung
   des PBS (`pbs_lxc_vmid`). Vor dem ersten Start werden alle Einbindungen und rohen
   LXC-Einträge aus der Sicherung entfernt; eingebunden wird nur die Nebenablage (das
   wird vor dem Start geprüft). Netz per DHCP, kein Autostart, Datenspeicher im
   Wartungsmodus *nur lesen*, keine GC-, Prune-, Verify- oder Sync-Jobs, keine
   Update-Meldungen. Die VMID wird dauerhaft aus allen Sicherungsjobs „alle Gäste“
   ausgenommen.
3. In Proxmox erscheint der Speicher **PBS-OFFSITE** (Benutzer, Namespace und
   Anmeldedaten wie beim echten PBS-Speicher). Sicherungen lassen sich dort durchsehen
   und **auf eine freie VMID** wiederherstellen. Die PBS-Oberfläche ist unter der
   angezeigten Adresse erreichbar.
4. **Alle Sicherungen prüfen** startet im Prüf-PBS eine Verifikation des ganzen
   Datenspeichers (`--ignore-verified false`, liest jeden Chunk; dauert Stunden).
5. **Beenden** entfernt den Speicher PBS-OFFSITE und löscht den Container. Die
   Nebenablage bleibt, bis sie unter „Offsite zurückholen“ aufgeräumt wird.

Solange die Prüfumgebung läuft, lässt sich ihre Nebenablage weder neu befüllen noch
umschalten noch aufräumen. Gelöscht wird nur ein Container mit der Marke
`offsite-pruefung`, entfernt nur ein Speicher, den die Prüfumgebung angelegt hat.
Scheitert der Start, wird alles Angelegte wieder entfernt.

### Nach einem Totalverlust (Reihenfolge)

1. ZFS-Host neu aufsetzen, Pool und `authorized_keys` einrichten, Add-on verbinden.
2. **Offsite zurückholen → Originalort**: die Quelle mit der vzdump-Ablage (z. B. `ZPool/VMGuest`)
   und den PBS-Datastore (z. B. `ZPool/PBS/NAS`). Fehlende Datasets werden angelegt.
3. **PBS-Server wiederherstellen** aus der neuesten vzdump-Datei (VMID wie vorher).
4. Übrige Gäste (z. B. den Docker-Host mit BackupPC) aus dem PBS wiederherstellen.
5. **Offsite zurückholen → Originalort** für BackupPC (Pool, Konfiguration, Home, ssh_config).

---

## 4. Backup-Ablauf im Detail

### Was `backup.sh` tut (läuft im Add-on-Container):

1. SSH-Agent starten und Hetzner-Key laden
2. `backup_nas.sh` via SSH-Pipe an die NAS senden (mit Agent Forwarding)
3. Nach Abschluss: Loki-Log senden, Status in `/data/logs/status.json` schreiben

### Was `backup_nas.sh` tut (läuft auf der NAS via SSH):

1. Abhängigkeiten prüfen/installieren (rsync, jq, zfsutils-linux)
2. Offsite-API-Token validieren
3. Alte `pre_rsync_*`-Snapshots löschen
4. Für jede Quelle mit `snapshot: true` einen ZFS-Snapshot erstellen: `<dataset>@pre_rsync_YYYY-MM-DD_HH-MM-SS`
5. Für **jede** Quelle aus `backup_sources` ein rsync an `<offsite_path>/<dest>/` (mit bis zu 5 Retries; `parallel: true` überträgt große Pools in Shards: je Verzeichnis der Tiefe 2 ein Teil; hat ein Verzeichnis 1024 oder mehr Unterverzeichnisse – etwa `.chunks` im PBS-Datenspeicher mit 65536 –, werden sie nach dem ersten Zeichen zu Teilen gruppiert, sonst kostet jeder winzige Teil eine eigene Verbindung. Die BackupPC-Pool-Härtung `--chmod=Fo-x` gilt nur für einen Baum mit `cpool/` und `pc/`)
   Bei `snapshot: true` begrenzt `path` die Kopie auf einen Unterordner des Datasets (absolut unter dem Mountpoint oder relativ). Enthält der kopierte Bereich Unter-Datasets, bricht der Lauf vor dem ersten Snapshot ab (sie wären im Snapshot leer).
6. ZFS-Snapshots wieder löschen
7. Storage-Box-Snapshot via API erstellen (`Snap_YYYY-MM-DD`)

Die Liste der geänderten Dateien jedes Laufs (rsync `--log-file`) liegt unter `/var/log/offsite-backup/rsync_itemized_<Zeit>.log` (eine Datei je Etappe), wird nach dem Lauf mit gzip komprimiert und nach 35 Tagen gelöscht. Bis 1.21.1 lag sie in `/tmp` – auf Proxmox ein tmpfs, also Arbeitsspeicher.

> Welche Quellen gesichert werden, steuert die Option `backup_sources` – siehe das `backup_sources`-Konzept in der [README](../README.md). Frühere Versionen hatten die drei rsync-Ziele fest verdrahtet; seit 1.3.0 ist die Liste konfigurierbar.

### Retry-Logik

rsync versucht bei Netzwerkfehlern automatisch neu (rc 10, 11, 12, 30, 35, 255):
- Standard: 5 Retries mit 120 Sekunden Pause
- IO-Timeout: 600 Sekunden ohne Datentransfer → Fehler

---

## 5. MQTT-Integration

Bei konfiguriertem MQTT werden folgende Entitäten als Auto-Discovery publiziert:

| Entität | Typ | Beschreibung |
|---------|-----|-------------|
| `sensor.backup_status` | Sensor | `success` / `failed` / `unbekannt` |
| `sensor.letzter_backup` | Timestamp-Sensor | Letzter Backup-Zeitstempel |
| `sensor.nachster_backup` | Timestamp-Sensor | Nächster geplanter Backup |
| `sensor.backup_fortschritt` | Sensor | Aktueller Schritt während Backup |
| `binary_sensor.backup_lauft` | Binary-Sensor | Läuft gerade ein Backup? |
| `binary_sensor.recovery_aktiv` | Binary-Sensor | Ist BackupPC Recovery aktiv? |
| `button.backup_starten` | Button | Backup manuell triggern |
| `switch.recovery_umgebung` | Switch | Recovery starten/stoppen |

---

## 6. Troubleshooting

### Dashboard zeigt „läuft", aber kein Fortschritt (Hänger)
Seit 1.4.0 erkennt das Add-on das selbst: Der Lauf-Status wird aus einer
Zustandssonde (screen + Prozess + RunDir + `exit_code` + `run.log`-Alter)
bestimmt, nicht mehr aus der bloßen `screen`-Existenz. Ein erkannter Hänger
(`stalled`/`crashed`) wird automatisch aufgeräumt (screen/Prozesse beendet,
verwaiste `pre_rsync`-Snapshots gelöscht, RunDir entfernt) und nach 30 min
**bis zu 3-mal automatisch wiederaufgenommen**. Der Fortschritt zeigt dann
„Hängt – Wiederaufnahme in ~N min (Versuch x/3)". Ein **manueller** Abbrechen-
Klick setzt den Marker `/data/aborted-by-user` und unterdrückt die Wiederaufnahme.
Global abschaltbar über die Option `auto_resume_backup: false`.

### Kein Lauf parallel zu BackupPC (BackupPC-Sperre und Etappen-Modus)
Liegt BackupPC auf dem ZFS-Host (auch in einem Container), läuft der Offsite-Lauf
nie gleichzeitig mit BackupPC. Ein Snapshot mitten im `BackupPC_nightly` wäre nur
crash-konsistent, und die Doppellast bremst beide Seiten aus.
- **Beim Start** prüft `backup_nas.sh`, ob BackupPC-Prozesse laufen
  (`BackupPC_dump|nightly|refCountUpdate|restore|archive`, `rsync_bpc`), und
  wartet bis zu 1 h. Bleibt BackupPC aktiv, endet der Lauf mit rc=75 ohne Snapshot.
- **Während des Transfers** prüft das Add-on jede Minute. Ist BackupPC zweimal in
  Folge aktiv, **pausiert** der Lauf (Aufräumen wie beim Abbruch, Snapshot wird
  verworfen). Fortschrittsanzeige: „Pausiert (Etappe n) – wartet, bis BackupPC
  ruhig ist".
- **Fortsetzung**: Ist BackupPC danach 30 min ununterbrochen ruhig, startet die
  nächste Etappe automatisch. rsync überträgt nur noch den Rest; der
  Storage-Box-Snapshot entsteht erst nach einem vollständigen Lauf, bis dahin
  bleibt der letzte `Snap_…` der saubere Rückfallpunkt. Keine festen Uhrzeiten.
- Nach dem Transfer (Hetzner-Snapshot, Retention) wird nicht mehr pausiert.
- **Fortsetzung auf demselben Snapshot** (seit 1.16.0): Bei einer Pause (und bei
  einer geplanten Wiederaufnahme nach Absturz) bleiben der ZFS-Snapshot und eine
  Merkliste der fertigen Teile auf dem ZFS-Host (`/var/lib/offsite-backup`). Die
  nächste Etappe arbeitet auf demselben Snapshot weiter und überträgt nur die
  offenen Teile; fertige Teile erscheinen im Log als „Shard fertig: … (aus
  früherer Etappe)". So entsteht über alle Etappen ein einheitlicher Stand.
  Live-Quellen ohne Snapshot werden in jeder Etappe neu abgeglichen. Der Stand
  wird verworfen, wenn er älter als 6 Tage ist (`RESUME_MAX_AGE`), die Quellen
  geändert wurden, ein Snapshot fehlt, bei manuellem Abbruch oder wenn die
  Absturz-Wiederaufnahme aufgibt. Solange er besteht, hält der Snapshot den
  Platz der seither in BackupPC gelöschten Daten fest.
- Ein **manueller Abbruch** beendet den Etappen-Modus, auch in der Pause (Knopf „Etappen-Modus beenden"). Gibt die Absturz-Wiederaufnahme nach 3 Versuchen auf, endet er ebenfalls. Zustand:
  `/data/catchup-pending`. Abschaltbar zusammen mit `auto_resume_backup: false`.

### Backup schlägt fehl: `error in libcrypto`
SSH-Key ist beschädigt. Schlüssel neu generieren und in der HA-Konfiguration eintragen.

### Backup schlägt fehl: `Permission denied (publickey)`
Public Key des `ssh_key_storage` nicht in der `authorized_keys` des ZFS-Storage-Hosts. Eintrag prüfen:
```bash
grep 'hassio' /root/.ssh/authorized_keys
```

### Backup schlägt fehl: `dataset does not exist`
`zfs_storage_host` zeigt auf den falschen Host oder `ZPool/BackupPC` existiert nicht.
Prüfen: `zfs list ZPool/BackupPC` auf dem konfigurierten ZFS-Storage-Host.

### Backup schlägt fehl: `dataset is busy`
Ein alter rsync-Prozess hält den ZFS-Snapshot belegt.
```bash
fuser /ZPool/BackupPC/.zfs/snapshot/
# Prozess identifizieren und ggf. beenden:
kill -9 <PID>
zfs destroy ZPool/BackupPC@pre_rsync_...
```

### Cron-Backup läuft nicht zur erwarteten Zeit
Der Container läuft in UTC. Beispiel: `0 18 * * 3` = Mittwoch 18:00 UTC = 20:00 CEST.

### Dashboard leer / API antwortet nicht
Add-on neu starten. Log im HA Add-on-Log prüfen (nicht das Backup-Log im Dashboard).

### SUPERVISOR_TOKEN nicht verfügbar
Add-on nicht mit `hassio_role: manager` konfiguriert. Recovery-Steuerung funktioniert nicht.
Sicherstellen, dass die `config.yaml` des Add-ons `hassio_role: manager` und `hassio_api: true` enthält.
