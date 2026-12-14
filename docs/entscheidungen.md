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

