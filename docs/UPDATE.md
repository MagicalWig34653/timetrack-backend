# Aktualisieren und Datenbank-Migrationen

- **Wofür:** Eine laufende Instanz auf eine neue Version bringen, inklusive Datenbank-Migration und Rückweg.
- **Voraussetzungen:** laufende Installation ([Compose](installation/compose.md) oder [Swarm](installation/swarm.md)) und eine aktuelle [Sicherung](installation/backup.md).
- **Dauer:** 5 bis 15 Minuten.

Kurzfassung: **erst sichern, dann die Migration mit dem neuen Image ausführen, dann das Backend wechseln.** Das Backend migriert nie von selbst.

## Wie Migrationen funktionieren

- Neue Versionen können das Datenbankschema ändern (neue Tabellen, Spalten, Indizes). Das erledigt der Befehl `migrate`; er führt nur Migrationen aus, die noch fehlen. Ein zweiter Lauf ohne neue Migrationen ändert nichts (idempotent).
- Das Backend startet mit `AUTO_MIGRATE=false` und migriert **nicht**. Passt das Schema nicht zur Version, meldet `/ready` den Status 503 und der Healthcheck lässt den neuen Container nicht „healthy" werden. Ein Update ohne Migration bleibt so folgenlos hängen, statt Fehler an Nutzer auszuliefern.
- Migrationen sind **additiv** (Hinzufügen, nicht Entfernen oder Umbenennen). Dadurch läuft die alte Version kurz mit dem neuen Schema weiter, etwa während eines Rolling-Updates oder nach einem Rollback.
- Ein „Complete" beim Migrations-Job gilt nur für das Image, mit dem er lief. Bei einer neuen Version muss er **erneut** laufen.

**Einmalige Netzumstellung (Swarm, Stand 30.12.2026):** Der Stack nutzt jetzt das Netz `timetrack_internal`. `update.sh` verlangt dafür einmal `--apply-stack-drift`; über den veröffentlichten Port gab es im Messlauf keinen Ausfall. **Ein Proxy als Dienst im Swarm erreicht das Backend dagegen nicht, bis er im neuen Netz hängt: gemessen 162 s, also knapp 3 Minuten.** Er braucht das neue Netz und dessen Subnetz. Vorher lesen: [Umstellung](DEPLOYMENT.md#einmalige-umstellung-auf-das-netz-timetrack_internal).

**Einmaliger Sitzungsverlust (Vertrag 0.43.0, SEC-15b):** Beim Update auf diese Version melden sich alle Nutzer neu an, weil das Sitzungscookie bei HTTPS nun `__Host-tt_session` heißt. Das ist beabsichtigt und kein Fehler; Daten bleiben erhalten.

## Compose (ein Server)

```sh
cd deploy/compose                 # dein Ordner mit compose.yaml und .env
# 1. Backup der Datenbank (siehe unten)
# 2. in .env den neuen Tag eintragen, z. B. TIMETRACK_IMAGE=ghcr.io/magicalwig34653/timetrack-backend:0.1.1
docker compose pull
docker compose --profile db up -d         # ohne gebündelte Datenbank: ohne --profile db
docker compose logs migrate               # zeigt, welche Migrationen liefen
```

Compose startet den Migrationsdienst bei jedem `up -d` vor dem Backend (`service_completed_successfully`). Es ist keine weitere Handlung nötig.

## Swarm (Cluster)

```sh
cd <Wurzelordner-des-deploy-Klons>/deploy/swarm
# 1. Backup der Datenbank (siehe unten)
# 2. in der .env (Wurzelordner des Klons) den neuen Tag eintragen (TIMETRACK_IMAGE=…), dann laden:
set -a; . ../../.env; set +a

# 3. Migration mit dem NEUEN Image; abwarten bis „Complete"
docker service update --force --with-registry-auth --image "$TIMETRACK_IMAGE" timetrack_migrate
docker service ps timetrack_migrate
docker service logs timetrack_migrate      # welche Migrationen liefen; bei Fehler: NICHT weitermachen

# 4. Backend wechseln (Rolling Update, start-first, Rückfall bei Fehlschlag)
docker service update --with-registry-auth --image "$TIMETRACK_IMAGE" timetrack_backend
docker service ps timetrack_backend
```

Während eines Rolling Updates laufen kurz alte und neue Replikas nebeneinander. Nutzer sehen dabei unter Umständen kurz den Update-Hinweis oder (selten) die Meldung „Die Anwendung konnte nicht geladen werden. Es läuft gerade ein Update.“; ein erneutes Laden nach wenigen Sekunden genügt. Dafür sollten alle Replikas dasselbe, eindeutige Image-Tag (kein `latest`) verwenden, siehe [Weiße Seite / MIME-Type](installation/probleme.md).

`--force` ist beim Migrations-Job nötig, wenn das Image unverändert bleibt (zum Beispiel bei `:latest`). Bei einem neuen Tag startet er auch ohne. Wer lieber `docker stack deploy` benutzt, setzt vorher `BACKEND_REPLICAS=0`, wartet die Migration ab und skaliert danach wieder hoch.

### Update-Skript (Swarm)

**Tags:** Jeder Build trägt `sha-<Backend-Commit>` und zusätzlich den eindeutigen Tag `sha-<Backend-Commit>-<PWA-Commit>`. Die PWA liegt in einem eigenen Repository; ein Planer prüft alle 15 Minuten, ob deren `main` schon ein Image hat, und baut sonst neu. `update.sh` bevorzugt den eindeutigen Tag, sodass PWA-Änderungen auch bei gleichem Backend-Commit als neuer Stand erkannt werden.

`deploy/swarm/update.sh` erledigt die Schritte 2 bis 4 in einem Lauf: Es sucht auf GHCR den neuesten `sha-<Commit>`-Tag (den Tag, der auf denselben Stand wie `latest` zeigt; gefunden in konstanter Zeit über das Image-Label `org.opencontainers.image.revision` und gegen den Digest von `latest` geprüft, nur als Rückfall werden alle Tags verglichen, damit es auch mit sehr vielen Images schnell bleibt), schreibt ihn als `TIMETRACK_IMAGE` in deine `stack.env` (Sicherung als `.env.bak`; eine alte `.env` wird noch gelesen), führt den Migrations-Job mit dem neuen Image aus, wartet auf „Complete“ und stellt erst danach das Backend per Rolling Update um. Schlägt die Migration fehl, bleibt das Backend unverändert.

```sh
deploy/swarm/update.sh --dry-run   # nur anzeigen, was passieren würde
deploy/swarm/update.sh                                  # fragt vorher nach der Datenbanksicherung
deploy/swarm/update.sh --tag sha-6c074f7 --yes            # bestimmten Stand erzwingen, ohne Rückfrage
```

Optionen: `--stack NAME` (Standard `timetrack`), `--force` (auch ohne Tag-Wechsel neu starten, idempotent), `--skip-migrate`, `--stack-file FILE`, `--stack-override FILE` (Overlay, wiederholbar; auch `STACK_OVERRIDE_FILES`). Weitere Modi: `--status` (Zustandsbericht), `--rollback` (Backend auf `.env.bak` zurück), `--self-update` (Skript vom `deploy`-Branch holen), `--version`. Fehlt der Dienst `<stack>_migrate`, stellt das Skript ihn aus `stack.yaml` wieder her. **Seit update.sh 2.8.0** gilt die Deploy-Sperre clusterweit ([Betrieb](BETRIEB.md#deploy-sperre)). **Seit update.sh 2.3.0 wird Konfigurationsdrift auch bei gleichem Image geprüft; seit 2.4.0 gehören Platzierung (Constraints, Präferenzen) und der optionale Dienst `backend-pinned` dazu.** Bei Drift stoppt das Update vor Änderungen. Nach Prüfung mit `--apply-stack-drift` erneut starten: zuerst Stack-Abgleich mit laufendem Image (einschließlich Digest) und laufender Replikazahl, danach Migration und Image-Update. Der Stack-Abgleich kann alle Dienste und weitere Overlay-Einstellungen ändern. `--status` meldet Drift mit Exit 1, `--dry-run` zeigt sie ohne Änderungen. Der erste Lauf nach dem Wechsel auf eine `stack.yaml` mit den Platzierungs-Variablen meldet deshalb einmalig Drift (neue Standard-Constraints, neuer Dienst `backend-pinned` mit 0 Replikaten) und braucht `--apply-stack-drift`. Existiert `<stack>_backend-pinned`, zieht `update.sh` es nach dem Backend auf dasselbe Image (auch bei `--rollback`); `--status` meldet abweichendes Image oder nicht laufende Replikate. Die Platzierungs-Variablen (`PINNED_*`, `EXCLUDE_LABEL`, `PLACEMENT_*`) werden vor jeder Änderung geprüft; `PINNED_REPLICAS` über 0 ohne `PINNED_NODE` bricht ab. Fehlende externe Secrets werden vor Änderungen gemeldet: zuerst `setup.sh` ausführen (legt fehlende Secrets an, vorhandene bleiben; eigene Secret-Namen prüfen mit `settings.sh show`). Benötigt `curl`, `docker`, `jq` auf einem Swarm-Manager. Einzelheiten und Fehlersuche: [Deployment](DEPLOYMENT.md), Abschnitte 2 und 13.

**Was ist neu (seit update.sh 2.5.0):** Vor der Rückfrage zeigt `update.sh` (auch bei `--dry-run`) die Änderungen zwischen dem laufenden und dem neuen Image: eine Zeile je `Neu:`-Zeile der Commit-Nachricht, sonst der Betreff. Die Liste schreibt die CI (`scripts/image-changes.sh --label`, gzip + base64) in das Image-Label `dev.timetrack.changes`; der Docker-Workflow checkt dafür mit `fetch-depth: 250` aus und betrachtet die neuesten 200 Commits. Die laufende Revision kommt aus dem Label `org.opencontainers.image.revision` des laufenden Images, sonst aus dessen `sha-`-Tag. Ohne Liste im Image (ältere Builds) oder ohne Registry-Zugriff erscheint ein Hinweis, das Update läuft weiter. Nicht aufgeführt: Merges, `[skip ci]`, `ci:`/`test:`-Betreffe und Commits, die nur `Tests/`, `.github/`, `docs/` oder `site/` berühren; PWA-Änderungen stehen im eigenen Repository und fehlen in der Liste. Test: `scripts/test-update.sh` (Abschnitt 20, Fake-Registry).

**Vorlage für andere Projekte (thermoctl-fleet, lab-hub, form-backend):** Kopieren und anpassen: (1) `scripts/image-changes.sh` unverändert (Label-Name und `CHANGES_SKIP_PATHS` an das Projekt anpassen); (2) in `update.sh` den Block „what is new“ (`changes_from_config`, `print_changes`, `show_whats_new`) und `image_config_of` (der Registry-Helfer, liefert die Config mit allen Labels); `show_whats_new` einmal nach der Ausgabe von „Neu:“ aufrufen; (3) im Docker-Workflow `fetch-depth: 250`, einen Schritt `echo "IMAGE_CHANGES=$(scripts/image-changes.sh --max 200 --label)" >> "$GITHUB_ENV"` und das Label `<label>=${{ env.IMAGE_CHANGES }}` im Build; (4) in `scripts/test-update.sh` Abschnitt 20 samt `curl`-Stub (Fake-Registry, kein Netz). Stolpersteine: ein flacher Checkout liefert eine leere oder zu kurze Liste (Tiefe 250 nötig); `update.sh` wird einzeln per `--self-update` verteilt, deshalb steht der Code inline und nicht in einer zweiten Datei; die Listen-Label-Größe wächst mit der Tiefe (200 Commits ≈ wenige KB); das laufende Image muss sein Revisions-Label oder einen `sha-<Commit>`-Tag haben, sonst zeigt das Skript die neuesten Einträge mit Hinweis; der Test muss `curl` für `ghcr.io` stubben, sonst wird das Netz berührt.

## Neues Image erzwingen (Swarm)

Swarm zieht ein Image nur, wenn sich die Zuordnung ändert. Bei einem beweglichen Tag wie `:latest` oder `:main` erzwingst du es so:

```sh
docker service update --force --with-registry-auth \
  --image ghcr.io/magicalwig34653/timetrack-backend:latest timetrack_backend
docker service inspect timetrack_backend --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}'   # zeigt Tag@sha256:… des neuen Standes
```

`--image` löst den Tag beim Aufruf neu in einen Digest auf und `--force` startet die Tasks auch dann neu, wenn der Digest gleich bleibt. Die Option `--resolve-image always` gibt es nur bei `docker stack deploy` (nicht bei `docker service update`; dort heißt das Gegenstück `--no-resolve-image`). Der Stack merkt sich den beim letzten Deploy aufgelösten Digest, deshalb zieht ein erneutes `stack deploy` mit demselben Tag nicht zwingend ein neueres Image. Der sichere Weg ist `docker service update --force --image …` wie oben. Für Produktion sind feste Tags (`0.1.0`, `sha-<kurz>`) besser, dann ist der Stand immer eindeutig.

## Prüfen

- Bereitschaft: im Swarm auf einem Knoten, bei Compose am Server: `curl -fsS http://127.0.0.1:18080/ready` (Port = `PUBLISHED_PORT`) antwortet mit `{"status":"ok"}`. Über die öffentliche Adresse ist `/ready` nach der [Proxy-Anleitung](installation/proxy.md) gesperrt (404); dort `https://deine-domain/` öffnen und anmelden.
- `docker service ps timetrack_backend` zeigt die neue Version als `Running`, die alte als `Shutdown`.
- Die PWA ist Teil des Images: Browser und Service Worker holen die neue Oberfläche beim nächsten Besuch, eine installierte PWA nach dem nächsten Start (Seite einmal neu laden).

## Zurück zur alten Version

```sh
docker service rollback timetrack_backend
# oder bewusst: --image …:<alter-Tag>
```

Das **Schema wird dabei nicht zurückgedreht**. Das ist meist unproblematisch, weil Migrationen additiv sind und die alte Version damit läuft. Ein echtes Zurückdrehen (`migrate --revert`) ist nur in Ausnahmefällen und nach einem Backup sinnvoll.

## Sicherung vor dem Update

Bei der mitgelieferten MariaDB:

```sh
docker compose exec -T db sh -c 'mariadb-dump -u"$MARIADB_USER" -p"$(cat /run/secrets/tt_db_password)" --single-transaction "$MARIADB_DATABASE"' | gzip > timetrack-$(date +%F).sql.gz
```

Bei eigener MariaDB mit `mariadb-dump --single-transaction` auf der Datenbank. Dateien liegen in der Datenbank und sind damit enthalten. Gesamtverfahren, Wiederherstellung und die Skripte `scripts/backup.sh` und `scripts/restore.sh`: [Betrieb und Backup](BETRIEB.md).

## Welche Version?

Für Produktion einen festen Tag verwenden (`0.1.0`, `sha-<kurz>`), nicht `:latest` oder `:main`. Neue Versionen und ihre Änderungen stehen im [Änderungsprotokoll](https://github.com/MagicalWig34653/timetrack-backend/blob/main/CHANGELOG.md) und bei den GitHub-Releases. Ausführlich zu Swarm und Proxy: [Deployment-Anleitung](DEPLOYMENT.md).
