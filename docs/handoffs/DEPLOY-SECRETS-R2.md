# DEPLOY-SECRETS Runde 2: Nachbesserung nach Abnahme (14.12.2026)

Karten 0BCC9D62 / 967F1380, Brain-Auftrag f-42f4dd26. Entscheidungen: `docs/entscheidungen.md` (14.12.2026, zweiter Eintrag).

## Befund → Behebung

| Befund | Behebung | Beleg |
|---|---|---|
| B1 Standardantworten scheitern an TLS | `DB_TLS` Standard `off` (stack.yaml, Vorlage, setup.sh); alte `.env` ohne `DB_TLS` behält `required` | `test-setup.sh` Fall 9; Swarm-Test Szenario 1 (MariaDB ohne TLS, nur Host/Passwort/Domain/Proxy getippt) |
| B2 Sackgasse nach Fehllauf, „Fertig“ trotz Fehler, falsche Werte nicht neu abgefragt | `rollout_stack` (lib.sh): Migration abwarten, bei Fehler Abbruch mit Ursache, danach Backend mit `BACKEND_REPLICAS`, auf `Running` und `/ready` warten, jeder Fehler = Fehlercode; läuft der Stack nicht, wird alles neu abgefragt, falsches DB-Secret durch `tt_db_password_<Zeit>` ersetzt | Fälle 10 bis 10d; Swarm-Test: falsches Passwort → Fehler, 0 Replikate; Wiederholung → 1 Replika, `/ready` 200 |
| B3 Migrationsanleitung nutzt `.env` nach Umbenennung | `.env` wird nicht mehr umbenannt, sondern an Ort und Stelle ergänzt (`.env.bak.<Zeit>`); Anleitung Schritt 3 bis 8 angepasst | Swarm-Test Szenario 2 (Schritt für Schritt nach `docs/DEPLOYMENT.md`) |
| B4 Abweichung von der Todolino-Vorlage | `.env` und `.env.example` im Wurzelordner, `.gitignore`, `update.sh`/`settings.sh`/`setup.sh` suchen dort; Rest siehe Dateivergleich unten | Fälle 14/14b; Sync-Skript im Wegwerf-Klon |
| B5 Trockenlauf auf bestehendem Stack zeigt falschen Plan | Trockenlauf liest Docker lesend, „vorhanden, unverändert“, fragt kein Passwort | Fall 11; Swarm-Test (dry run auf laufendem Stack) |
| B6 APNs-Schlüssel nur als Pfad | Inhalt verdeckt einfügen oder Pfad; Antwortdatei `APNS_PRIVATE_KEY` | Fall 12 (inkl. Pseudoterminal-Einfügen) |
| B7 Inventur unvollständig | Tabelle in `docs/DEPLOYMENT.md` ergänzt, Test prüft jede Variable aus `stack.yaml` | Fall 15; Folgekarte E574E953 (Einstellungen in der Oberfläche) |
| B8 Rotation: falsche Meldung „entfernt“ | alter Stand wird neu ausgerollt, dann Entfernen; Meldung „NOCH VORHANDEN“ falls nicht entfernbar | Fälle 13/13b |
| B9 Swarm-Test testet keine Standardwerte, holt Skript aus `origin/main` | Test fährt Pseudoterminal mit Standardantworten, echter deploy-Branch-Klon, altes Skript aus dem Commit vor der Entfernung | Protokoll unten |
| B10 Spaltenausrichtung mit Umlauten | war in Runde 1 bereits per `pad()` behoben, jetzt getestet | Fall 11 |

## Dateivergleich mit der Todolino-Vorlage (`origin/deploy`)

Gleich: `.env.example`, `.gitignore`, `README.md`, `deploy/swarm/{lib,setup,settings,update}.sh`, `stack.yaml`, `docs/BETRIEB.md`. Nur Timetrack: `LICENSE`, `migrate-dir.sh`, `override.example.yaml`, `docs/DEPLOYMENT.md`, `docs/UPDATE.md`, `docs/installation/`.

Nicht übernommen (Folgekarten im Todolino-Projekt Timetrack):

- E574E953 „Betriebs-Einstellungen in der Oberfläche“: `config-registry.tsv`, `config-help.tsv`, `config-extra.tsv`, `stack.settings.yaml`, `stack.settings-previous.yaml`, TUI-Menü
- F5146803 „Betriebsskripte nachziehen“: `scripts/{backup-db,restore-db,db-common,swarm-deploy}.sh`, `healthcheck.sh`, `lock.sh`, `placement.sh`, `secrets.sh`, `changes.sh` (inline in `update.sh`), Overlays `stack.{mail,push,pinned,s3}.yaml` (inline in `stack.yaml`)
- Keine Lücke (nur Todolino): `stack.{anthropic,github,openai}.yaml`, `docs/GITHUB-APP-EINRICHTUNG.md`

## Protokoll Wegwerf-Swarm (`scripts/test-swarm-setup.sh`, 59/59)

```
# scenario 1: fresh install, interactive, UNCHANGED default answers
ok 1 - docker-in-docker Swarm and MariaDB (without TLS) are up
ok 2 - deploy branch cloned (built by scripts/sync-deploy-branch.sh)
ok 3 - the branch has .env.example and a .gitignore that ignores .env in its root
ok 4 - wrong database password: setup.sh fails with a non-zero exit code (1)
ok 5 - wrong database password: no success message
ok 6 - wrong database password: the output names the password as the cause
ok 7 - wrong database password: the backend was not started (0 replicas)
ok 8 - wrong database password: not printed
ok 9 - the default answer for the database TLS is 'off' (written to .env)
ok 10 - repeat with the right password succeeds (0)
ok 11 - repeat: success message
ok 12 - GET /ready answers 200 through the published port
ok 13 - the backend runs with 1 replica (the 0 of the failed run was not carried over)
ok 14 - the wrong database secret was replaced by a new one (tt_db_password_<time>)
ok 15 - the old wrong database secret was removed
ok 16 - exactly six secrets exist
ok 17 - services timetrack_backend and timetrack_migrate exist
ok 18 - start address: GET / for a browser (Accept: text/html) answers 200 (got 200)
  info: GET / without Accept: text/html -> 200 (API clients unchanged)
ok 19 - .env has mode 600
ok 20 - no secret value in .env
ok 21 - the clone stays clean: .env and the backups are ignored by git
ok 22 - settings.sh show lists the secrets without values
# rotation in the real Swarm
ok 23 - rotate smtp (0)
ok 24 - the backend service now uses tt_smtp_password_20261214112701
ok 25 - the old placeholder secret was removed
ok 26 - backend stays ready after the rotation
ok 27 - rotate db (0)
ok 28 - backend is ready with the rotated database password
ok 29 - rotate vapid (0)
ok 30 - backend is ready with the new VAPID key
ok 31 - an invalid APNs key is refused before anything is changed (1)
ok 32 - settings set + apply (0)
ok 33 - the changed setting reached the service
ok 34 - setup.sh again on the running stack is idempotent (0)
ok 35 - still exactly six secrets after the re-run
ok 36 - dry run on the existing stack shows the real plan, asks for nothing (0)
# scenario 2: migration of an old install, step by step as docs/DEPLOYMENT.md describes it
ok 37 - second Swarm is up
ok 38 - the former create-secrets.sh and stack file are taken from the commit before their removal (6a92246)
ok 39 - old create-secrets.sh created the old secrets
ok 40 - the old stack is deployed (0 replicas)
ok 41 - the old stack runs and is ready
ok 42 - step 1: backup contains .env and .env.bak
ok 43 - step 2: deploy branch cloned next to the old directory
ok 44 - step 2: update.sh --version reports 2.x
ok 45 - step 3: setup.sh --dry-run asks nothing and plans to create nothing (0)
ok 46 - step 3: the dry run did not touch the copied .env
ok 47 - step 3: setup.sh --no-deploy completes the .env (0)
ok 48 - step 3: .env keeps DB_HOST/DB_TLS and names the adopted secrets
ok 49 - step 3: a copy of the old .env stays as .env.bak.<time>
ok 50 - step 3: the old secrets were not re-created (same secret ID)
ok 51 - step 3: the running stack was not changed (--no-deploy)
ok 52 - step 4: migrate-dir.sh compares the old and the new files (rc=0)
ok 53 - step 6: docker stack config renders the new file with the .env of the clone root
ok 54 - step 7: update.sh --status finds the .env in the clone root
ok 55 - step 8: docker stack deploy with the new stack.yaml
ok 56 - step 8: the backend is ready after the deploy with the new file
ok 57 - step 8: the storage secret is still the old one
ok 58 - step 8: update.sh --status reports no drift (only the unreachable public URL)
ok 59 - setup.sh again on the migrated stack is idempotent (0)

59/59 passed
exit=0
```
