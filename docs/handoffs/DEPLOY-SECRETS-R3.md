# DEPLOY-SECRETS Runde 3: Nachbesserung nach Abnahme „Needs changes“ (14.12.2026)

Karten 0BCC9D62 / 967F1380, Brain-Auftrag f-42f4dd26. Entscheidungen: `docs/entscheidungen.md` (14.12.2026, dritter Eintrag).

## Befund → Behebung

| Befund | Behebung | Beleg |
|---|---|---|
| N1 Nach fehlgeschlagener Rotation hält `setup.sh` den laufenden Stack für gestoppt | Ursache: `docker service ps` listet beendete Tasks vor dem laufenden. `task_state` (lib.sh) liest jetzt `DesiredState\|CurrentState` und nimmt für das Backend nur Tasks mit Soll-Zustand `Running`; `stack_ok` nutzt das | `test-setup.sh` Fall 16 (Stub listet einen beendeten Task zuerst; rot auf altem Stand, grün jetzt); Swarm-Test: Rotation mit falschem DB-Passwort, danach `--dry-run` und `setup.sh` ohne Passwortfrage |
| N2 Ursachenmeldung „Die Datenbank lehnt Benutzer oder Passwort ab“ fehlt | `migrate_hint` liest `--tail 2000` statt 40 (die Zeile „Access denied“ steht weit oberhalb der Wiederholungszeilen); Swarm-Test prüft jetzt den genauen Meldungstext statt nur „passwort“ | `test-setup.sh` Fall 10b (300 Zeilen Log nach der Ursache; rot auf altem Stand); Swarm-Test Prüfung 1a |
| N3 `stack.yaml` weicht in „networks“ und „source“ von der Vorlage ab | `source:` übernommen (Langform bei allen sechs Secrets; `docker stack config` rendert vorher und nachher identisch). `networks` bewusst **nicht**: ein benanntes Overlay-Netz würde im laufenden Stack das Standardnetz ersetzen (Netz wird neu angelegt, kurze Unterbrechung der Verbindung zu Proxy und Datenbank), die Proxy-Doku und `TRUSTED_PROXY_CIDRS` gehen vom Standardnetz aus. Folgekarte siehe unten | `test-setup.sh` (`source:`-Prüfung); `docker stack config`-Vergleich |
| N4 Rotation mit falschem Passwort dauert ~8 min ohne Fortschritt, Meldung „ein Dienst nutzt es noch“ stimmt nicht | `wait_state` meldet alle 30 s den Zustand; `wait_update` erkennt das Zurückrollen durch Swarm (`UpdateStatus`) sofort statt „Running“ des alten Tasks als Erfolg zu werten; Entfernen des neuen Secrets wird bis `SETUP_SECRET_RM_WAIT` (90 s) wiederholt; die Meldung nennt „ist entfernt“ oder „NOCH VORHANDEN (Docker meldet: …)“, den falschen Satz gibt es nicht mehr | `test-setup.sh` Fälle 13 bis 13d; Swarm-Test: Dauer der Rotation gemessen |
| N5 `SECRET_*_NAME` fehlt in der Inventur, Zeile „Veraltet“ als kaputte Tabelle | Zeile „Secret-Namen“ ergänzt, Erklärabsatz hinter die Tabelle; Test schließt `SECRET_*_NAME` nicht mehr aus | `docs/DEPLOYMENT.md`, `test-setup.sh` Fall 15 |

## Folgekarte

- Stack-Netzwerk `internal` (Overlay) wie bei Todolino: Karte EAD6332B im Todolino-Projekt Timetrack (Umstellung am laufenden Stack planen, Proxy-Doku und `TRUSTED_PROXY_CIDRS` anpassen, Driftvergleich in `update.sh` prüfen). `configs`/`healthcheck.sh` bleiben unter F5146803.


## Protokoll Wegwerf-Swarm (`scripts/test-swarm-setup.sh`, 69/69, Stand e4d28fb)

```
# scenario 1: fresh install, interactive, UNCHANGED default answers
ok 1 - docker-in-docker Swarm and MariaDB (without TLS) are up
ok 2 - deploy branch cloned (built by scripts/sync-deploy-branch.sh)
ok 3 - the branch has .env.example and a .gitignore that ignores .env in its root
ok 4 - wrong database password: setup.sh fails with a non-zero exit code (1)
ok 5 - wrong database password: no success message
ok 6 - wrong database password: the output shows the cause message (database refuses user or password)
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
ok 24 - the backend service now uses tt_smtp_password_20261214123708
ok 25 - the old placeholder secret was removed
ok 26 - backend stays ready after the rotation
ok 27 - rotate db (0)
ok 28 - backend is ready with the rotated database password
ok 29 - rotate vapid (0)
ok 30 - backend is ready with the new VAPID key
  info: rotation with a wrong database password took 109 s (exit code 1)
  | Laufende Verbindungen bleiben bis zum Neustart gültig; das Ausrollen unten startet die Replikate neu.
  | [00:01] Rolle den Stack 'timetrack' mit der aktuellen Env-Datei aus ...
  | [00:01] Das laufende Backend-Image und die Replikazahl bleiben erhalten; ein Versionswechsel läuft über update.sh.
  | [00:33] ... 'timetrack_backend' ist noch nicht Running (Zustand: Starting, 30 s von 240 s)
  | [01:04] ... 'timetrack_backend' ist noch nicht Running (Zustand: Starting, 61 s von 240 s)
  | [01:34] ... 'timetrack_backend' ist noch nicht Running (Zustand: Starting, 91 s von 240 s)
  | [01:46] Fehler: Swarm hat das Update des Backends zurückgerollt: die neue Konfiguration startet nicht (docker service logs timetrack_backend). Der alte Stand läuft weiter.
  | [01:46] WARNUNG: Ausrollen fehlgeschlagen: die Env-Datei zeigt wieder auf 'tt_db_password_20261214123827'. Der Stack wird auf den alten Stand zurückgesetzt ...
  | [01:46] Rolle den Stack 'timetrack' mit der aktuellen Env-Datei aus ...
  | [01:47] Das laufende Backend-Image und die Replikazahl bleiben erhalten; ein Versionswechsel läuft über update.sh.
  | [01:49] Stack ausgerollt.
  | [01:49] Fehler: Rotation von 'db' fehlgeschlagen. Zurückgesetzt: Stack läuft mit 'tt_db_password_20261214123827', das neue Secret 'tt_db_password_20261214124103' ist entfernt. Ursache prüfen (docker service logs timetrack_backend) und wiederholen.
ok 31 - wrong database password in a rotation: the run fails (1)
ok 32 - wrong database password in a rotation: finished within 7 minutes (109 s, was about 8 minutes)
ok 33 - wrong database password in a rotation: the message says the new secret is removed
ok 34 - wrong database password in a rotation: .env names the old secret again
ok 35 - wrong database password in a rotation: exactly six secrets remain (the new one is gone)
ok 36 - wrong database password in a rotation: the old backend is still ready
ok 37 - after the failed rotation: setup.sh --dry-run on the running stack asks for no password (0)
ok 38 - after the failed rotation: setup.sh on the running stack asks for no password (0)
ok 39 - after the failed rotation: still exactly six secrets
ok 40 - after the failed rotation: the backend is ready
ok 41 - an invalid APNs key is refused before anything is changed (1)
ok 42 - settings set + apply (0)
ok 43 - the changed setting reached the service
ok 44 - setup.sh again on the running stack is idempotent (0)
ok 45 - still exactly six secrets after the re-run
ok 46 - dry run on the existing stack shows the real plan, asks for nothing (0)
# scenario 2: migration of an old install, step by step as docs/DEPLOYMENT.md describes it
ok 47 - second Swarm is up
ok 48 - the former create-secrets.sh and stack file are taken from the commit before their removal (6a92246)
ok 49 - old create-secrets.sh created the old secrets
ok 50 - the old stack is deployed (0 replicas)
ok 51 - the old stack runs and is ready
ok 52 - step 1: backup contains .env and .env.bak
ok 53 - step 2: deploy branch cloned next to the old directory
ok 54 - step 2: update.sh --version reports 2.x
ok 55 - step 3: setup.sh --dry-run asks nothing and plans to create nothing (0)
ok 56 - step 3: the dry run did not touch the copied .env
ok 57 - step 3: setup.sh --no-deploy completes the .env (0)
ok 58 - step 3: .env keeps DB_HOST/DB_TLS and names the adopted secrets
ok 59 - step 3: a copy of the old .env stays as .env.bak.<time>
ok 60 - step 3: the old secrets were not re-created (same secret ID)
ok 61 - step 3: the running stack was not changed (--no-deploy)
ok 62 - step 4: migrate-dir.sh compares the old and the new files (rc=0)
ok 63 - step 6: docker stack config renders the new file with the .env of the clone root
ok 64 - step 7: update.sh --status finds the .env in the clone root
ok 65 - step 8: docker stack deploy with the new stack.yaml
ok 66 - step 8: the backend is ready after the deploy with the new file
ok 67 - step 8: the storage secret is still the old one
ok 68 - step 8: update.sh --status reports no drift (only the unreachable public URL)
ok 69 - setup.sh again on the migrated stack is idempotent (0)

69/69 passed
exit=0
```
