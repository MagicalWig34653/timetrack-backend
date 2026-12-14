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

