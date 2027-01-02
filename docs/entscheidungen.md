# Entscheidungen (Kurzform)

Ausführliche Entscheidungen stehen als ADRs unter [decisions/](decisions/), Index in [README.md](README.md#adr-index).
Diese Datei hält nur kurze Einträge (Datum, Entscheidung, Grund), die keinen eigenen ADR brauchen.

## 04.12.2026: Pool-Timeouts, keine zweite Lösung

- **Entscheidung:** Die Pool-Timeouts der Produktion sind mit POOL-FIX (02.11.2026, `4b42364`) behoben: `/ready` prüft jeden Event-Loop, Keep-Alive je Loop schließt tote Verbindungen. Es kommt kein zweiter Fix dazu. Der Stand von heute wurde erneut geprüft: Pool-Code seit dem Fix unverändert, Suite auf SQLite und MariaDB, Ergebnis in `docs/handoffs/POOL-FIX.md` (Nachprüfung).
- **Grund:** Ursache und Gegenmittel sind belegt (Handoff POOL-FIX); seitdem keine neue Meldung im Repository. Offen bleibt nur, dass die Black-Hole-Tests ein nicht eingechecktes Linux-Gerüst brauchen (Restbefund als eigene Karte).

## 05.12.2026: Black-Hole-Pooltests als CI-Schritt im MariaDB-Job

- **Entscheidung:** Die zwei Black-Hole-Tests laufen als eigener Schritt im Job „Swift tests (MariaDB 12.3)“: socat per apt im `swift:6.3-noble`-Job-Container, `POOL_PROXY=1`, `scripts/pool-blackhole-freeze.sh` als `/work/freeze.sh`; der Schritt schlägt fehl, wenn ein Test nicht als *passed* im Log steht (skipped zählt als Fehler). Kein lokaler Kaltbuild (Colima 4 GiB, OOM).
- **Grund:** Antwort Lino FC42EBEF auf Karte 097736CB; reproduzierbarer Beleg ohne lokale Speicherlast.

## 06.12.2026: „Was ist neu“ im update.sh, Code inline

- **Entscheidung:** `update.sh` zeigt vor der Rückfrage die Änderungsliste zwischen laufendem und neuem Image (Karte 409945C2, Vorlage Todolino). Die Liste liegt als Label `dev.timetrack.changes` im Image (CI: `scripts/image-changes.sh --label`, `fetch-depth: 250`). Der Code steht inline in `update.sh` (kein separates `changes.sh` wie bei Todolino) und der vorhandene Registry-Helfer `label_of` baut auf dem neuen `image_config_of` auf. Kein zweiter Registry-Weg, keine neue Abhängigkeit (nur curl, awk, gzip, base64).
- **Grund:** `--self-update` holt nur `update.sh`; eine zweite Datei fehlte auf bestehenden Servern. Die Vorlage für thermoctl-fleet, lab-hub und form-backend steht in `docs/UPDATE.md`.

## 14.12.2026: Deploy-Vorlage wie Todolino, Umfang begrenzt (Karten 0BCC9D62, 967F1380)

- **Entscheidung:** `setup.sh`/`settings.sh`/`lib.sh` ersetzen `create-secrets.sh` und die handgepflegte `.env`. Übernommen sind Ablauf und Regeln der Todolino-Vorlage (Eingabe aller Secrets verdeckt, Zufallsschlüssel automatisch, Rotation per Zeitstempel-Secret, Migration alter Namen). Nicht übernommen: Einstellungen in der Datenbank, Registry-TSV, TUI (das Backend hat keine DB-Einstellungen). Env-Datei heißt `stack.env` (Modus 600, nur Secret-Namen); die alte `.env` wird als `.env.legacy` übernommen. Standardnamen `tt_*` bleiben; vorhandene (auch umbenannte) Secrets werden unverändert adoptiert. `storage` rotiert nur mit `--accept-data-loss` (kein Vorgängerschlüssel im Backend), `vapid` nur nach Bestätigung (alle Push-Abos ungültig). Der Datenbankbenutzer bleibt Sache des Betreibers; bei `db`-Rotation nur ein `ALTER USER`-Hinweis ohne Wert. `deploy/compose/init-secrets.sh` unverändert.
- **Grund:** Auftrag Brain f-42f4dd26; Dateien auf dem Server sollen keine Klartext-Passwörter brauchen, Rotation und Migration sollen ohne Handarbeit gehen. Der Umfang ist auf das begrenzt, was das Backend heute kann.

## 14.12.2026: Nachbesserung nach Abnahme (Block): Env-Datei, DB_TLS, Wiederholbarkeit (f-42f4dd26, Runde 2)

- **Entscheidung:** (1) Die Env-Datei heißt `.env` und liegt wie bei Todolino im Wurzelordner des deploy-Klons (Skriptordner `…/deploy/swarm` ohne `Package.swift` im Wurzelordner); lose kopierte Skripte nutzen `.env` daneben, ein Entwicklungs-Checkout (dort ist `.env` die Compose-Datei) `deploy/swarm/stack.env`. Eine ältere `stack.env` wird gelesen und nach `.env` umgezogen (`stack.env.legacy`); eine alte `.env` wird an Ort und Stelle ergänzt (Sicherung `.env.bak.<Zeit>`), nicht mehr umbenannt. Der deploy-Branch bekommt `.env.example` (Wurzel) und `.gitignore`. (2) `DB_TLS` ist standardmäßig `off` (Vorgabe: Datenbank ohne TLS); eine bestehende `.env` ohne `DB_TLS` behält `required`, weil der Stack so bisher lief. (3) Ausrollen: läuft das Backend, bleiben Image und Replikazahl; sonst Migration mit 0 Replikaten, Migration abwarten, bei Fehler Abbruch mit Ursache (TLS, Passwort, unbekannte Datenbank, Verbindung), danach Backend mit `BACKEND_REPLICAS` (Standard 1), auf `Running` und `/ready` warten; jeder Fehler ist ein Fehlercode ohne „Fertig“. (4) Läuft der Stack nicht, werden alle Werte erneut abgefragt; ein vorhandenes, falsches DB-Secret wird durch `tt_db_password_<Zeit>` ersetzt. (5) APNs-Schlüssel als Inhalt (verdeckt eingefügt) oder Pfad. (6) Fehlgeschlagene Rotation: alter Stand wird erneut ausgerollt, danach erst das neue Secret entfernt; die Meldung nennt den tatsächlichen Verbleib.
- **Nicht übernommen, mit Folgekarte (Todolino-Projekt Timetrack):** Betriebs-Einstellungen in der Oberfläche/Datenbank (`config-*.tsv`, `stack.settings*.yaml`, Settings-Key-Secrets), TUI-Einstellungsmenü, die Zusatz-Overlays `stack.{mail,push,pinned,s3}.yaml` (bei Timetrack inline in `stack.yaml`), `changes.sh` (inline in `update.sh`), `healthcheck.sh`, `lock.sh`, `placement.sh`, `secrets.sh`, `backup-db.sh`/`restore-db.sh`/`swarm-deploy.sh`. Nur bei Todolino sinnvoll und deshalb keine Lücke: `stack.{anthropic,github,openai}.yaml`, `docs/GITHUB-APP-EINRICHTUNG.md`.
- **Grund:** Abnahme-Befunde B1 bis B10 (Standardantworten scheiterten an TLS, Sackgasse nach Fehllauf, Migrationsanleitung zeigte auf eine umbenannte Datei, Abweichung vom Todolino-Layout). Kein neues Verhalten über die Befunde hinaus.

## 14.12.2026: Nachbesserung nach Abnahme (Needs changes): Task-Zustand, Ursachenmeldung, Rotation (f-42f4dd26, Runde 3)

- **Entscheidung:** (1) Der Zustand des Backends wird aus Soll-/Ist-Zustand der Tasks gelesen (`DesiredState|CurrentState`), nicht mehr aus der ersten Zeile von `docker service ps` (beendete Tasks stehen davor). (2) Beim Ausrollen eines laufenden Stacks wird zusätzlich der `UpdateStatus` von Swarm geprüft: ein von Swarm zurückgerolltes Update ist ein Fehler, auch wenn der alte Task wieder `Running` meldet. (3) Das Entfernen eines Secrets wird bis zu 90 s wiederholt (`SETUP_SECRET_RM_WAIT`), die Meldung nennt das tatsächliche Ergebnis samt Docker-Text. (4) `stack.yaml` verwendet die Langform `source:` für Secrets wie die Todolino-Vorlage; `networks` wird **nicht** übernommen (legt am laufenden Stack ein neues Netz an, Proxy-Doku geht vom Standardnetz aus), Folgekarte im Todolino-Projekt.
- **Grund:** Abnahme-Befunde N1 bis N5. Kein neues Verhalten über die Befunde hinaus; keine neuen Abhängigkeiten.

## 18.12.2026: BoringSSL-Lizenztext folgt dem Pin (Dependabot #29)

- **Entscheidung:** Rote Dependabot-PRs werden auf ihrem Branch repariert und gemergt. In `scripts/licenses/` liegt je gepinnter BoringSSL-Revision genau eine Datei; zieht ein Pin um, wird die alte Datei nach Textvergleich durch die neue Revision ersetzt.
- **Grund:** `scripts/third-party-notices.sh` bricht bei unbekannter Revision absichtlich ab (Image-Build rot); eine nicht mehr gepinnte Revision liest niemand, sie bleibt in der Git-Historie.

## 20.12.2026: GitHub Pages zählt nicht als Live-System für Dependency-Merges

- **Entscheidung:** PRs, die `site/` ändern, dürfen nach grüner CI gemergt werden, obwohl `pages.yml` dabei die Doku-Website neu veröffentlicht. Server ändern sich durch einen Merge nicht: `docker.yml` legt nur ein Image in GHCR ab, ausgerollt wird von Hand mit `update.sh`. Vorprerelease-Sprünge (hier `swift-cbor` 1.0.0-rc.1 auf rc-3) werden wie Major geprüft.
- **Grund:** Die Website ist statische Doku und wird bei jedem Doku-Commit ohnehin neu gebaut (Karte C6683BB2).

## 22.12.2026: Deploy-Vorlage, zweiter Teil (Karte F5146803)

- **Entscheidung:** Übernommen aus Todolino: `lock.sh` (clusterweite Sperre als Swarm-Config, Labels `timetrack.lock.*`; `setup.sh`, `settings.sh`, `update.sh`; ersetzt die lokale `/tmp`-Sperre von `update.sh`), aus `secrets.sh` nur die Eingabe eines eingefügten Schlüssels am Stück (`read_apns_key`), aus `db-common.sh` nur `MARIADB_ROOT_PASSWORD_FILE` und `MYSQL_PWD`. `backup.sh`/`restore.sh` liegen jetzt auch im Branch `deploy`. `update.sh` trägt eine wortgleiche Kopie von `lock.sh` (Regel vom 06.12.: `--self-update` holt nur diese Datei), ein Test vergleicht beide.
- **Nicht übernommen, weil schon vorhanden:** `backup-db.sh`/`restore-db.sh` (`scripts/backup.sh`/`restore.sh` mit Manifest und Prüfsummen), `swarm-deploy.sh` (`update.sh` und `lib.sh` rollen selbst aus), `healthcheck.sh` (das Image hat `curl`, `/ready` steht in `stack.yaml`), `placement.sh` (Platzierungs-Slots in `stack.yaml`, Prüfung in `update.sh`), Overlays `stack.{mail,push,pinned,s3}.yaml` (alles über `.env` in einer Datei, ENV-STACK), `changes.sh` (06.12.).
- **Grund:** Keine zweite Lösung für etwas, das Timetrack bereits kann.

## 01.12.2026: Dependabot: transitives Paket direkt deklarieren

- **Entscheidung:** Wechselt eine Abhängigkeit ein transitives Paket, dessen Modul wir direkt importieren, wird das neue Paket direkt in `Package.swift` deklariert (hier `swift-cbor`, Modul `CBOR`, für webauthn-swift 1.0.0-beta.4; `bd9593e`). Kein Pinnen der alten Version.
- **Grund:** Der Dependabot-PR „minor-and-patch“ (#23, Lauf 46182591644) scheiterte am Linker mit `undefined reference … SwiftCBOR` in `WebAuthnService.swift`; ein Pin hätte künftige Sicherheitsupdates von webauthn-swift blockiert.

## 02.12.2026: Dependabot: Redocly 2 übernehmen, rote PRs reparieren

- **Entscheidung:** Redocly CLI Major 2 übernommen (#20), API-Seitenbau angepasst (`--openapi`, `--inlineBundle`; `6557608`). Rote Dependabot-PRs werden auf ihrem Branch repariert und gemergt, nicht geschlossen.
- **Grund:** Der Pages-Build (Lauf 46808621350) brach mit Redocly 2 ab; Schließen hätte Dependabot nur denselben PR neu öffnen lassen.

## 24.12.2026: Grenzen für Datums- und Importeingaben

- **Entscheidung:** Buchungen, Arbeitsmodelle, Abschnitte, Importzeilen und Statistik nehmen nur Jahre von 1970 bis zum laufenden Jahr plus 5 an. Eine Excel-Datei darf über alle Blätter höchstens 1 Million Zellen belegen.
- **Grund:** Das Zeitkonto wird tageweise gerechnet; der Aufwand einer Anfrage muss begrenzt bleiben. Bereits gespeicherte Werte ändert das nicht.

## 25.12.2026: Release-Lauf verträgt ein vorhandenes Release

- **Entscheidung:** Gibt es zum Tag schon ein Release oder einen Entwurf, lädt `release.yml` die Dateien dazu (`--clobber`), behält Titel, Notizen und Entwurfsstatus und hängt den Notizkopf mit dem Quellcode-Angebot einmal an. Test: `scripts/test-release-step.sh`.
- **Grund:** `gh release create` scheiterte bei einem von Hand angelegten Release, das Release blieb ohne Dateien (Karte 5AB9A787). Veröffentlicht wird ein Entwurf nicht automatisch.

## 27.12.2026: Swarm-Netz `internal` (Karte EAD6332B)

- Der Stack nutzt ein eigenes Overlay `internal` (`attachable`), Definition wie im Todolino-Backend (`deploy/swarm/stack.yaml`). Grund: gleiche Vorlage für beide Stacks.
- Umstellung laufender Stacks über `update.sh --apply-stack-drift`, kein neuer Schalter und kein automatischer Proxy-Umbau. Das alte Netz `timetrack_default` bleibt liegen.

## 31.12.2026: Netzumstellung, Prüfschritt und Unterbrechung (Abnahme f-fb0551d3)

- Geprüft wird die Bereitschaft am Knoten über den veröffentlichten Port, durch den Proxy nur die Oberfläche. Grund: Die Proxy-Anleitung sperrt `/ready` und `/health` öffentlich; `update.sh --status` meldet dann zwei erwartete Probleme (Skript unverändert, `deploy/swarm/**` nicht angefasst).
- Für einen Proxy im Swarm nennt die Doku den Messwert 162 s. Grund: Ohne Größenordnung kann der Betreiber kein Zeitfenster wählen.

## 02.01.2027: PWA einmal je Lauf bauen (Karte D0997EE2)

- **Entscheidung:** `docker.yml` baut die PWA in einem eigenen Job, beide Architektur-Images übernehmen dieselben Dateien; die CI vergleicht `/srv/pwa` beider Images, vor dem Anlegen der Tags. Das Baudatum bleibt in den Skripten. Vorlage: LAB Hub (C60FB99A).
- **Grund:** Getrennte Bauten ergaben verschiedene Dateinamen; mit Replikaten auf beiden Architekturen kann der Start an einem fehlenden Skript scheitern.
