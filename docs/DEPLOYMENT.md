# Deployment-Anleitung: Timetrack in Produktion (Docker Swarm, eigene MariaDB, eigener Reverse Proxy)

Stand: 17.10.2026 (Paket D2). Diese Anleitung führt Schritt für Schritt zu einer laufenden Instanz unter
`https://timetrack.example.org`. Sie ersetzt nicht [BETRIEB.md](BETRIEB.md) (Backup, Restore, Hintergründe, Nachweise),
sondern verweist dorthin. Für den Einstieg: [Installation](INSTALLATION.md) (Auswahl Compose oder Swarm, Ersteinrichtung). Diese Seite ist die ausführliche Referenz für den Swarm. Beispielwerte (`timetrack.example.test`, `db.internal.example.test`, `ABCDE12345`) sind
**Platzhalter**; ersetzen Sie sie. Alles Genannte ist aus dem Code und den Skripten abgeleitet; was **nicht** auf einem echten
Swarm, einem echten Proxy oder gegen die echte MariaDB 12.3.3 ausprobiert wurde, steht in Abschnitt 17 („Bekannte Lücken“) und ist an den Stellen mit
„nicht erprobt“ markiert.

Zielbild:

```
Internet ──TLS──> Reverse Proxy (nginx/Traefik, eigene Verwaltung)
                      │  http://<Knoten>:18080  (Routing Mesh, auf jedem Knoten)
                      ▼
                Swarm-Dienst  timetrack_backend  (Port 8080, liefert API + PWA)
                      │  TCP 3306 (TLS)
                      ▼
                vorhandene MariaDB 12.3.3 (nicht Teil des Stacks)
```

Dateien: [../deploy/swarm/stack.yaml](../deploy/swarm/stack.yaml) (Stack ohne Datenbank-Container),
[../deploy/swarm/stack.env.example](../deploy/swarm/stack.env.example) (Vorlage der `.env`, Referenz aller Variablen),
[../deploy/swarm/setup.sh](../deploy/swarm/setup.sh) (Einrichtung: Einstellungen **und** Secrets abfragen, ausrollen),
[../deploy/swarm/settings.sh](../deploy/swarm/settings.sh) (Einstellungen ändern, Secrets rotieren),
[../deploy/swarm/update.sh](../deploy/swarm/update.sh) (Updates).

## 1. Voraussetzungen

| Voraussetzung | Hinweis |
| --- | --- |
| Linux-Server, amd64, Docker (Engine) mit **aktivem Swarm** (`docker info` zeigt `Swarm: active`) | Ein Knoten genügt. `docker swarm init` ist Sache des Betreibers; diese Anleitung provisioniert nichts. |
| Zugriff auf ein **Manager**-Knoten-Terminal | Secrets und Stack werden dort angelegt. |
| DNS-Eintrag `timetrack.example.org` → Server (A/AAAA) | Muss öffentlich auflösen, wenn die iOS/macOS-App Passkeys nutzen soll (Abschnitt 11). |
| TLS-Zertifikat für den Host, am Reverse Proxy | Das Backend spricht intern nur HTTP. Browser und Passkeys brauchen HTTPS (Ausnahme nur `localhost`). |
| Reverse Proxy (nginx, Traefik o. ä.), den Sie selbst betreiben | Anforderungen und Beispiele: [Reverse Proxy und TLS](installation/proxy.md). |
| Vorhandene MariaDB 12.3.3 | Vom Stack aus per TCP erreichbar, TLS empfohlen ([Eigene MariaDB](installation/mariadb.md)). Wird nicht verändert außer um eine neue Datenbank und einen neuen Benutzer. |
| Container-Image des Backends | Z. B. `ghcr.io/<owner>/timetrack-backend:<tag>` (Veröffentlichung durch Paket W1). Jede Registry geht, die die Knoten erreichen; bei privater Registry `docker login` und `--with-registry-auth`. Selbst bauen: BETRIEB.md Abschnitt 5.1 und 7 (nativer amd64-Build empfohlen). |
| Gebaute PWA | Teil des Container-Images: Die CI baut das Image aus Backend **und** PWA (Repository `timetrack-pwa`, Referenz `PWA_REF`, Standard `main`). Nichts auf den Knoten zu kopieren; Node wird nur beim Bauen gebraucht, nicht im Betrieb. Selbst bauen: `docker build --build-context pwa-src=../timetrack-pwa -t ... .` (EINRICHTUNG.md). |
| `openssl`, `curl` auf dem Server | Für `setup.sh` (Zufallsschlüssel) und die Prüfungen. |

Das Backend und die PWA müssen zueinander passen (Vertragsversion). Das Image enthält beides; der PWA-Stand steht im Image-Label `org.opencontainers.image.pwa.revision`. Bauen Sie aus zusammengehörigen Ständen; der Vertrag steht im Kopf von
[../contracts/openapi.yaml](../contracts/openapi.yaml), der Stand der PWA in deren Repository.

## 2. Repository-Dateien auf den Server bringen

Sie brauchen den Ordner `deploy/swarm/` (`stack.yaml`, `setup.sh`, `settings.sh`, `update.sh`, `lib.sh`, `lock.sh`). Am einfachsten der `deploy`-Branch (unten) oder dieser Ordner per scp/rsync auf den Manager-Knoten. **Es gibt keine Datei, die Sie von Hand ausfüllen müssen:** `setup.sh` fragt alles ab und schreibt `.env` (Modus 600, keine Passwörter darin). Die Datei liegt im Wurzelordner des Klons (neben `.env.example`), nicht unter `deploy/swarm/`; ein Klon des Branches `deploy` bleibt dadurch sauber (`.env` steht dort in `.gitignore`).

```sh
cd ~/timetrack-deploy/deploy/swarm
./setup.sh           # fragt Einstellungen und Geheimnisse ab, legt Secrets an, rollt aus (Abschnitt 4)
```

**Skript und Stack-Datei vom `deploy`-Branch holen.** Der Branch `deploy` enthält nur Betriebsdateien (kein Quellcode) und wird bei jeder Änderung an `deploy/swarm/` automatisch aus `main` neu erzeugt (Workflow `deploy-branch.yml`). Zwei Wege, immer die neueste Fassung von `update.sh` und `stack.yaml` zu haben:

```sh
# a) Klon des Branches (empfohlen): einmal klonen, später nur ziehen
git clone --branch deploy --single-branch --depth 1 https://github.com/OWNER/timetrack-backend.git timetrack-deploy
cd timetrack-deploy && git pull --ff-only          # holt die neuesten Skripte; die .env liegt im Wurzelordner und ist nicht im Git

# b) nur das Skript, wenn es schon kopiert vorliegt: ersetzt sich selbst, zeigt vorher die Unterschiede
./update.sh --self-update                           # fragt nach, behält die alte Fassung als update.sh.prev
./update.sh --self-update --dry-run                 # nur anzeigen
./update.sh --self-update --script-ref <Commit>     # einen bestimmten Commit festnageln (Commit-Pin)
```

`OWNER` ist der GitHub-Konto-/Organisationsname aus deinem Image (`ghcr.io/OWNER/timetrack-backend`); `--self-update` leitet die Quelle (`raw.githubusercontent.com/OWNER/timetrack-backend/deploy/deploy/swarm/update.sh`) daraus ab, `--script-url` überschreibt sie. Das Skript ersetzt sich nie ungefragt: Es lädt in eine Temporärdatei, prüft Kopfzeile, Version, Endmarke und `bash -n`, zeigt Version, sha256 und `diff`, fragt (außer mit `--yes`) und sichert die alte Fassung. Beim normalen Start weist es nur mit einer Warnung darauf hin, wenn auf dem Branch eine andere Fassung liegt (abschaltbar mit `--no-self-check` oder `UPDATE_SELF_CHECK=0`). Vertrauensanker ist TLS zu GitHub; wer mehr will, pinnt mit `--script-ref` einen geprüften Commit. Nach einem `--self-update` das Skript neu starten. Im Klon liegen die Dateien unter `deploy/swarm/` (dort `./setup.sh`, `./settings.sh`, `./update.sh`; die `.env` liegt zwei Ebenen höher im Wurzelordner des Klons). `stack.yaml` muss neben `update.sh` liegen (der Klon liefert sie mit); sie wird gebraucht, wenn ein Dienst wiederhergestellt werden muss, optional mit Overlay-Dateien (`--stack-override`, `STACK_OVERRIDE_FILES`). Ein vorhandenes, von Hand gewachsenes Verzeichnis umstellen: nächster Unterabschnitt.

`.env` enthält keine Passwörter (nur die Namen der Docker-Secrets), kann aber interne Adressen verraten: nicht ins öffentliche Repository, in ein privates Konfigurations-Repository ist in Ordnung.

### Bestehendes Verzeichnis auf den deploy-Branch umstellen

Für einen Manager, auf dem schon ein Stack läuft und das Verzeichnis von Hand gewachsen ist (zum Beispiel ein altes `create-secrets.sh`, eine umbenannte und selbst veränderte Stack-Datei wie `timetrack-stack.yml`, ein alter `update.sh`, dazu die versteckten Dateien `.env` und `.env.bak`). Ziel: Skripte und Stack-Datei kommen per `git pull --ff-only` bzw. `update.sh --self-update` aus dem Branch `deploy`, die eigenen Änderungen bleiben erhalten, der laufende Stack wird nicht unterbrochen. Der Plan ändert das alte Verzeichnis nie; der Rückweg ist jederzeit der alte `docker stack deploy`-Aufruf. Es ändert sich nichts an Datenbank, Secrets und Daten.

**Was der Branch enthält und was `update.sh` erwartet.** Der Klon hat die Dateien **in Unterordnern**, nicht im Wurzelverzeichnis:

| Pfad im Klon | Inhalt |
|---|---|
| `deploy/swarm/stack.yaml` | offizielle Stack-Datei (heißt **`stack.yaml`**, nicht `timetrack-stack.yml`) |
| `deploy/swarm/update.sh` | Update-Skript (Version 2.x) |
| `deploy/swarm/setup.sh`, `settings.sh`, `lib.sh`, `lock.sh` | Einrichtung (übernimmt auch eine alte `.env` und die `tt_*`-Secrets), Einstellungen und Secret-Rotation |
| `.env.example` (im Wurzelordner des Klons; im Quell-Repository `deploy/swarm/stack.env.example`) | Referenz aller Variablen, nur die Startwerte sind aktiv (keine Datei zum Ausfüllen) |
| `.gitignore` (Klon) | hält `.env`, `.env.bak*` und `.env.legacy` aus Git heraus |
| `scripts/backup.sh`, `scripts/restore.sh` | Sicherung und Wiederherstellung ([Betrieb](BETRIEB.md), Abschnitte 2 und 3) |
| `deploy/swarm/override.example.yaml` | Vorlage für ein Overlay mit lokalen Ergänzungen |
| `deploy/swarm/migrate-dir.sh` | lesender Vergleich alter Dateien mit dem Branch (ändert nichts) |
| `docs/`, `README.md`, `LICENSE` | Betriebsdokumentation |

`update.sh` sucht die Stack-Datei **nur** unter dem festen Namen `stack.yaml` (neben dem Skript, sonst im aktuellen Verzeichnis) oder über `--stack-file FILE`; sie wird nur gebraucht, wenn der Dienst `timetrack_migrate` fehlt und wiederhergestellt werden muss. Beim normalen Update liest das Skript die Stack-Datei nicht: es schreibt das neue Image in die `.env`, startet den Migrationsjob per `docker service update` und rollt das Backend per `docker service update --image` aus. **Eine veränderte Stack-Datei bleibt daher bei Updates unberührt**, wirkt aber nur, wenn man selbst `docker stack deploy` ausführt. Die `.env` sucht das Skript im Wurzelordner des Klons (zwei Ebenen über `deploy/swarm/`), sonst neben dem Skript, im aktuellen Verzeichnis oder über `--env-file FILE`; eine ältere `stack.env` (erste Fassung von `setup.sh`) wird noch gelesen, `setup.sh` zieht sie nach `.env` um. Pflicht in der `.env` sind `TIMETRACK_IMAGE` (das Skript braucht daraus Registry und Repository), `DB_HOST`, `PUBLIC_BASE_URL`, `WEBAUTHN_RP_ID` und `WEBAUTHN_ORIGIN` (die Stack-Datei verweigert sonst das Rendern). Alles andere ist optional. Die Secrets liegen als Swarm-Secrets (`tt_db_password`, `tt_storage_secret_key`, `tt_vapid_private_key` sowie `tt_smtp_password`, `tt_oidc_client_secret`, `tt_apns_private_key`) im Cluster, **nicht** im Verzeichnis (`setup.sh` liest sie nur einmalig ein und zeigt sie nie wieder); im Klon muss deshalb nichts davon liegen. **Alle sechs müssen im Cluster existieren**, sonst scheitert `docker stack deploy`; die drei optionalen legt `setup.sh` bei Bedarf als Platzhalter an (Abschnitt 4).

**Alles steuert die `.env`.** Seit ENV-STACK reicht `stack.yaml` jede Backend-Variable durch (leer = nicht gesetzt) und das Backend entscheidet selbst, welche optionalen Funktionen laufen; ein Block zum Einkommentieren und ein Overlay für APNs, SMTP oder OIDC sind nicht mehr nötig:

| Eigene Änderung in der alten Stack-Datei | Jetzt |
|---|---|
| APNs (`APNS_*`, Secret `tt_apns_private_key`) | `APNS_KEY_ID`, `APNS_TEAM_ID`, `APNS_BUNDLE_IDS` in der `.env`; das Secret existiert schon (Schlüssel) |
| SMTP (E-Mail-Wiederherstellung) | `SMTP_HOST`, `SMTP_PORT`, `SMTP_TLS`, `SMTP_FROM`, `SMTP_FROM_NAME`, `SMTP_USER` in der `.env`; Secret `tt_smtp_password` |
| OIDC | `OIDC_*` in der `.env`; Secret `tt_oidc_client_secret` |
| `TRUSTED_PROXY_*`, `PWA_CSP_MODE`, `DB_*`, `PUBLISHED_PORT`, `BACKEND_REPLICAS`, `BACKEND_PLACEMENT`, `PLACEMENT_CONSTRAINT_1..3`, `PLACEMENT_SPREAD`, `PINNED_NODE`/`PINNED_REPLICAS` (Dienst `backend-pinned`), `EXCLUDE_LABEL`, `APPLE_APP_IDS`, `SESSION_*`, `PUSH_ALLOWED_HOSTS`, `MODULES_DISABLED`, Wartungs- und Aufbewahrungswerte | nur `.env` (Liste: `.env.example`) |
| Schalter je Funktion | `SMTP_ENABLED`, `OIDC_ENABLED`, `APNS_ENABLED`, `WEB_PUSH_ENABLED`, `APPLE_APP_IDS_ENABLED`: `true`, `false` oder leer (automatisch) |
| Lokales Dateispeicher-Volume | Overlay (`override.example.yaml`), dazu `BACKEND_PLACEMENT` auf einen Knoten |
| Eigene Netzwerke (`networks:`), zusätzliche Labels, andere Ressourcenlimits, Variablen, die `stack.yaml` nicht kennt | Overlay |

**Overlay nur für Sonderfälle.** Wer die Datei im Klon bearbeitet, bekommt beim `git pull --ff-only` Konflikte oder Abbrüche. Besser bleibt `stack.yaml` unverändert; Sonderfälle (Netzwerke, Labels, Limits, Volumes) stehen in einer ungetrackten Datei `override.yaml` (Vorlage `override.example.yaml`; `.env`, `.env.bak` und `override.yaml` sind nicht im Git). Sie wird als zweite Compose-Datei angegeben: `docker stack deploy -c stack.yaml -c override.yaml timetrack`. Compose führt die Dateien zusammen: `environment` pro Schlüssel (das Overlay gewinnt), `secrets` und `ports` als Listen, einzelne Werte (zum Beispiel `replicas`) werden ersetzt; ein Eintrag der Basisdatei lässt sich per Overlay nicht entfernen. Mit `docker stack config -c stack.yaml -c override.yaml` sieht man vorher das Ergebnis. `update.sh` braucht das Overlay nur bei der Wiederherstellung eines fehlenden Migrationsdienstes: `--stack-override override.yaml` (wiederholbar) oder `STACK_OVERRIDE_FILES="override.yaml"` (durch Leerzeichen getrennt) ab Version 2.1.0. **Ohne Sonderfall brauchst du keine `override.yaml`.**

**Schritt für Schritt.** Alles auf dem Manager-Knoten; `ALT` ist das bisherige Verzeichnis (hier `~/timetrack`), `NEU` das neue Nachbarverzeichnis. `OWNER` und die Repository-URL aus dem Image-Namen übernehmen. Nichts davon ändert das alte Verzeichnis oder den laufenden Stack, bis Schritt 8.

```sh
# 1. Sichern: ganzes Verzeichnis (inkl. versteckter Dateien) und den Ist-Zustand des Clusters festhalten
BK=~/timetrack.backup-$(date +%Y%m%d)
cp -a ~/timetrack "$BK" && ls -la "$BK"                  # .env und .env.bak müssen dabei sein
docker stack services timetrack > "$BK/ist-services.txt"
docker stack ps timetrack --no-trunc > "$BK/ist-tasks.txt"
docker service inspect timetrack_backend --pretty > "$BK/ist-backend.txt"
docker service inspect timetrack_backend --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}'   # Image notieren (Rückweg)
docker service inspect timetrack_backend --format '{{.Spec.Mode.Replicated.Replicas}}'            # Replikas notieren
docker secret ls                                          # tt_db_password, tt_storage_secret_key, tt_vapid_private_key (+ optionale) müssen existieren
# Datenbank-Backup wie in Abschnitt 14 (die Umstellung ändert kein Schema, ein frisches Backup ist trotzdem Pflicht)

# 2. Branch in ein NEUES Nachbarverzeichnis klonen (nicht in das alte)
cd ~ && git clone --branch deploy --single-branch --depth 1 https://github.com/OWNER/timetrack-backend.git timetrack-deploy
cd ~/timetrack-deploy/deploy/swarm && ./update.sh --version       # erwartet: update.sh Version 2.x

# 3. .env und lokale Dateien übernehmen (kopieren, nicht verschieben). Die .env gehört in den WURZELORDNER des Klons.
cp -p ~/timetrack/.env ~/timetrack-deploy/.env
cp -p ~/timetrack/.env.bak ~/timetrack-deploy/ 2>/dev/null || true
chmod 600 ~/timetrack-deploy/.env
# Secrets: nichts zu kopieren, sie liegen als Swarm-Secrets im Cluster. Die neue stack.yaml referenziert immer alle sechs;
# setup.sh ergänzt die alte .env an Ort und Stelle (die bisherige Fassung bleibt als .env.bak.<Zeit> erhalten), lässt
# vorhandene tt_*-Secrets (auch umbenannte über SECRET_*_NAME) unberührt und legt fehlende optionale als Platzhalter an.
# Fehlt in der alten .env DB_TLS, bleibt es bei 'required' (so lief der Stack bisher). Erst der Probelauf, dann ohne --no-deploy:
cd ~/timetrack-deploy/deploy/swarm
./setup.sh --dry-run                                      # zeigt, was übernommen und was angelegt würde (ändert nichts)
./setup.sh --no-deploy                                    # ergänzt die .env, legt nur Fehlendes an, rollt noch nicht aus

# 4. Alt gegen neu vergleichen (lesend; ändert nichts). Der Abschnitt ".env-Vorschlag" nennt die Zeilen, die in die .env gehören
./migrate-dir.sh --old-stack ~/timetrack/timetrack-stack.yml --old-env ~/timetrack/.env
diff -u ~/timetrack/timetrack-stack.yml stack.yaml | less        # vollständiger Vergleich; alt = "-", neu = "+"

# 5. Vorgeschlagene Zeilen in die .env übernehmen (kein override.yaml nötig; nur für Sonderfälle: cp override.example.yaml override.yaml)
${EDITOR:-nano} ../../.env

# 6. Gerenderte Stack-Konfiguration prüfen (rendert nur, deployt nichts) und mit dem Ist-Zustand vergleichen
set -a; . ../../.env; set +a
docker stack config -c stack.yaml > ~/neu-gerendert.yml        # nur mit Sonderfall-Overlay: zusätzlich -c override.yaml
docker stack config -c ~/timetrack/timetrack-stack.yml > ~/alt-gerendert.yml
diff -u ~/alt-gerendert.yml ~/neu-gerendert.yml | less    # jede Zeile erklären können; nur Gewolltes darf übrig bleiben

# 7. Zustand prüfen und Trockenlauf des Updates im neuen Verzeichnis
./update.sh --status                                      # .env gegen laufendes Image; muss "ok" melden
./update.sh --dry-run --tag sha-4b42364                   # ändert nichts; zeigt Tag, Ablauf und fehlenden Migrationsdienst

# 8. Deploy mit der neuen Datei. TIMETRACK_IMAGE in .env muss das AKTUELL laufende Image bleiben (Schritt 1),
#    damit dieser Schritt nur Konfiguration angleicht und kein Update ist.
docker stack deploy --with-registry-auth --resolve-image never -c stack.yaml timetrack     # mit Sonderfall-Overlay: zusätzlich -c override.yaml
docker stack services timetrack; ./update.sh --status

# 9. Erst danach das eigentliche Update, mit festgenageltem Tag (siehe Hinweis unten)
./update.sh --tag sha-4b42364
```

**Erwartung zu Schritt 8.** `docker stack deploy` ändert nur Dienste, deren Spezifikation sich gegenüber dem laufenden Zustand unterscheidet. Zeigt der Vergleich in Schritt 6 keinen Unterschied am Backend, bleibt es unberührt. Jede Abweichung (zum Beispiel ein anderer Standardwert, ein anderes Limit, ein neues Netzwerk) löst ein Rolling Update (`start-first`, Rollback bei Fehlschlag) des Backends aus, **ohne Ausfall bei einem gesunden Replikat**; der Migrationsjob läuft nur erneut, wenn sich sein Image oder seine Spezifikation ändert. Das Backend startet nur, wenn `/ready` 200 liefert (Schema aktuell). Datenverlust ist ausgeschlossen: Der Stack hat keine Volumes, die Daten liegen in der externen Datenbank.

**Image pinnen.** Der Tag `sha-4b42364` (Stand vor dem `__Host-`-Cookie, SEC-15b) ist der letzte, den die Apple-App noch ohne Anpassung versteht; neuere Tags setzen bei HTTPS das Cookie `__Host-tt_session`, dafür muss die Apple-App angepasst sein (`docs/handoffs/SEC-15B.md`), und alle Nutzer müssen sich einmal neu anmelden. Bis die angepasste App verteilt ist: immer mit `--tag` aufrufen, **nie** ohne (ohne `--tag` nimmt `update.sh` das neueste Image). `update.sh --dry-run --tag sha-4b42364` bestätigt, dass der Tag in der Registry existiert; gibt es nur die eindeutige Form `sha-4b42364-<PWA-Commit>`, diese mit `--tag` angeben. Später ohne `--tag` aktualisieren.

**Rückweg.** Das alte Verzeichnis `~/timetrack` bleibt unverändert liegen. Hat Schritt 8 etwas Unerwünschtes bewirkt: `docker service rollback timetrack_backend` (Image und Konfiguration des Backends zurück), oder den alten Stand per `docker stack deploy` wiederherstellen:

```sh
cd ~/timetrack && set -a; . ./.env; set +a              # .env.bak enthält die vorherige Fassung
docker stack deploy --with-registry-auth --resolve-image never -c timetrack-stack.yml timetrack
```

Das Image-Tag aus Schritt 1 notiert zu haben genügt, um jederzeit auf den alten Stand zu kommen (`TIMETRACK_IMAGE` in der `.env` setzen oder `docker service update --image <notiertes Image> timetrack_backend`). Das Datenbankschema wird dabei **nicht** zurückgesetzt (Abschnitt 13). Das neue Verzeichnis kann bei Bedarf gelöscht werden, das alte nur, wenn der neue Weg einige Wochen fehlerfrei lief.

**Was in der eigenen Stack-Datei zu prüfen ist** (Ergebnis von Schritt 4 und 6):

1. Lokale `environment`-Einträge, die `stack.yaml` nicht kennt (nur eigene Variablen; APNs, SMTP und OIDC sind jetzt `.env`-Variablen) und die zugehörigen Einträge unter `secrets:`.
2. Die `image:`-Zeilen: in `stack.yaml` kommen sie aus `TIMETRACK_IMAGE` (kein fester Tag in der Datei).
3. `ports:` (Port, `mode: ingress` oder `host`) und `PUBLISHED_PORT`, die Firewallregel und `TRUSTED_PROXY_CIDRS` (Abschnitt 9).
4. `deploy:` (Replikas, `placement.constraints`, Ressourcenlimits, `update_config`, `rollback_config`, `restart_policy`) und die Healthcheck-Zeilen.
5. `networks:` und `volumes:` (die offizielle Datei hat genau ein eigenes Overlay-Netz `internal`, im Swarm `timetrack_internal`, und keine Volumes; ein Volume für lokalen Dateispeicher steht als auskommentierter Block bereit).
6. Namen der Secrets (`tt_*`; bei einem anderen `--prefix` beim Anlegen müssen die Namen in Stack- oder Overlay-Datei dazu passen).
7. Zeilen, die der Vergleich als „nur in der alten Datei“ meldet, ob sie noch gebraucht werden (ältere Fassungen enthielten Übergangslösungen).
8. In der `.env`: `TIMETRACK_IMAGE`, `PUBLIC_BASE_URL`, `WEBAUTHN_RP_ID`, `WEBAUTHN_ORIGIN`, `DB_HOST`, außerdem `VAPID_SUBJECT` (sonst bleibt Web Push aus), die APNs-/SMTP-/OIDC-Zeilen laut Vorschlag, `PWA_CSP_MODE` (Standard `enforce`) und `TRUSTED_PROXY_CIDRS`.

## 3. Datenbank vorbereiten (vorhandene MariaDB)

Ausgelagert auf die Seite **[Eigene MariaDB vorbereiten](installation/mariadb.md)**: Datenbank und Benutzer mit minimalen Rechten (SQL), starkes Passwort, `max_allowed_packet`, TLS-Regeln und Verbindungstest.

## 4. Einrichtung und Secrets (`setup.sh`)

Das Backend liest Geheimnisse aus Docker-Secrets (`/run/secrets/...`, Konvention `<NAME>_FILE`, siehe BETRIEB.md Abschnitt 5.4). **Alle Geheimnisse gibst du direkt im Skript ein** (versteckte Eingabe, zweimal), keine Passwortdatei: Datenbank-Passwort, SMTP-Passwort, OIDC-Client-Secret, den APNs-`.p8`-Schlüssel (Inhalt einfügen, oder ein Pfad, wenn die Datei auf dem Server liegt). Die Zufallsschlüssel (Speicher-Schlüssel, VAPID-Schlüssel) erzeugt das Skript selbst. Werte erscheinen nie in der Ausgabe, nie in der Env-Datei und nie als Docker-Argument (nur über stdin).

```sh
cd ~/timetrack-deploy/deploy/swarm
./setup.sh --dry-run          # Probelauf: fragt alles ab, zeigt den Plan, schreibt und legt nichts an
./setup.sh                    # echt: Abfrage, Zusammenfassung, Secrets anlegen, Migration, Backend starten, /ready prüfen
./setup.sh --save-generated /root/tt-keys   # zusätzlich die erzeugten Schlüssel in ein 0600-Verzeichnis sichern (Passwortmanager)
```

Ablauf: Voraussetzungen (Swarm-Manager) → Stack, Image, Datenbank (Host, Port, Name, Benutzer, TLS, **Passwort**) → öffentliche Adresse, Passkey-RP, Proxy-Netze, Port, Apple-App-IDs → optional E-Mail, OpenID Connect, APNs → Zusammenfassung und Bestätigung → `.env` schreiben, Secrets anlegen → Deploy mit 0 Replikaten, Migrationsjob abwarten (scheitert er, bricht das Skript mit Ursache und Hinweis ab, das Backend bleibt aus), Backend starten und auf `Running` warten, `/ready` prüfen. Erst danach erscheint „Fertig“; in jedem anderen Fall endet das Skript mit einem Fehlercode. **Nach einem Fehler einfach noch einmal starten:** läuft der Stack nicht, werden alle Werte erneut abgefragt (die Vorschläge stammen aus der `.env`), und ein bereits angelegtes, aber falsches Datenbank-Passwort wird durch ein neues Secret `tt_db_password_<Zeit>` ersetzt (das alte wird nach dem Ausrollen entfernt).

**TLS zur Datenbank.** Standard ist `DB_TLS=off` (MariaDB ohne TLS, wie in [Eigene MariaDB](installation/mariadb.md) beschrieben). Hat die Datenbank ein Zertifikat, bei der Frage `required` wählen (Zertifikatsprüfung; ein selbstsigniertes Zertifikat besteht sie nicht). Eine ältere `.env` ohne `DB_TLS` behält `required`, so lief sie bisher. Das Datenbank-Passwort muss zum Datenbank-Benutzer passen (SQL siehe [Eigene MariaDB](installation/mariadb.md)); der Benutzer wird vom Skript nicht angelegt.

Ohne Terminal (Automatisierung, Tests): `./setup.sh --non-interactive --yes --answers-file antworten.env` mit `KEY=VALUE`-Zeilen (die Namen der `.env`, dazu `PUBLIC_DOMAIN`, `DB_PASSWORD`, `SMTP_PASSWORD`, `OIDC_CLIENT_SECRET`, `APNS_PRIVATE_KEY` (Inhalt mit `\n` statt Zeilenumbrüchen) oder `APNS_KEY_SOURCE` (Pfad); jedes Geheimnis auch als `<KEY>_FILE`). Die Datei wird gelesen, nie ausgeführt; danach löschen. Wiederholter Aufruf ist idempotent: vorhandene Secrets und Werte bleiben, `--reconfigure` fragt alles erneut ab.

**Bestehender Stack (Migration).** Liegt neben dem Skript noch eine alte `.env` und existieren die alten Secrets (`tt_db_password`, `tt_storage_secret_key`, `tt_vapid_private_key`, optional `tt_smtp_password`, `tt_oidc_client_secret`, `tt_apns_private_key`, auch umbenannte über `SECRET_*_NAME`), dann ergänzt `setup.sh` die `.env` an Ort und Stelle (die alte Fassung bleibt als `.env.bak.<Zeit>`), **fasst kein vorhandenes Secret an** (Docker-Secrets sind unveränderlich) und erwartet die Datei im Wurzelordner des Klons. Läuft der Stack schon, bleiben Image und Replikazahl des Backends erhalten; ein Versionswechsel geht über `update.sh`. `create-secrets.sh` gibt es nicht mehr.

| Secret | Inhalt | Folge des Verlusts |
| --- | --- | --- |
| `tt_db_password` | Passwort des DB-Benutzers (eingegeben) | Neues Passwort setzen und per `settings.sh secret-rotate db` einspielen; kein Datenverlust. |
| `tt_storage_secret_key` | Base64 von 32 Zufallsbytes (AES-256-GCM), erzeugt | **Gespeicherte S3-Zugangsdaten und Gruppen-Linktokens nicht mehr entschlüsselbar**: S3-Dateien unlesbar (HTTP 503 `storage_unavailable`), bis ein Admin die S3-Daten neu einträgt. DB und lokale Dateien nicht betroffen. **Nicht ohne Not rotieren** (das Skript verlangt dafür `--accept-data-loss`). Wird S3 nie verwendet, ist der Schaden gering, der Schlüssel muss aber gesetzt sein. |
| `tt_vapid_private_key` | P-256-Schlüssel (32 Byte, Base64url), erzeugt | Push-Abonnements ungültig; Geräte müssen neu abonnieren. |
| `tt_smtp_password`, `tt_oidc_client_secret` | eingegeben, nur falls genutzt, sonst Platzhalter | Neu eintragen (`secret-rotate`). |
| `tt_apns_private_key` | nur falls APNs genutzt (sonst Platzhalter): PEM-Text des Apple-`.p8`-Schlüssels (EC P-256) | Push an die Apple-Apps fällt aus; Schlüssel bei Apple neu erzeugen (oder aus dem Passwortmanager) und per `secret-rotate apns --value-file` einspielen. |

**Platzhalter für optionale Secrets.** `stack.yaml` referenziert `tt_smtp_password`, `tt_oidc_client_secret` und `tt_apns_private_key` immer, weil Swarm einen Stack mit nicht vorhandenen Secrets nicht ausrollt. `setup.sh` legt deshalb jedes dieser drei, das nicht mit einem echten Wert angelegt wird, als **Platzhalter** an (Inhalt `TIMETRACK_PLACEHOLDER_UNSET`, Docker erlaubt keine leeren Secrets). Der Einstiegspunkt des Images und das Backend behandeln Platzhalter wie „nicht gesetzt“. Eine Funktion später einschalten: Variablen mit `settings.sh set …` setzen, das echte Geheimnis mit `settings.sh secret-rotate <smtp|oidc|apns>` einspielen (ersetzt den Platzhalter).

### Inventur der Stack-Variablen (`.env`)

`setup.sh` schreibt nur Werte, die vom Standard abweichen oder zwingend sind; alles andere bleibt dem Standard der Vorlage überlassen.

| Klasse | Variablen | Behandlung |
|---|---|---|
| Wird abgefragt (Pflicht) | `TIMETRACK_IMAGE`, `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER`, `DB_TLS`, `PUBLIC_BASE_URL`, `WEBAUTHN_RP_ID`, `WEBAUTHN_ORIGIN` (letzte drei aus `PUBLIC_DOMAIN` abgeleitet), `TRUSTED_PROXY_CIDRS`, `PUBLISHED_PORT`, `VAPID_SUBJECT`, `APPLE_APP_IDS` | Abfrage mit Prüfung; Domain einmal, Rest abgeleitet |
| Optionale Blöcke | `SMTP_*`, `OIDC_*`, `APNS_*` samt zugehörigem Secret | Nur bei „ja“ abgefragt, sonst Platzhalter-Secret und Funktion aus |
| In der Betriebs-Oberfläche denkbar (später) | `SESSION_TTL_HOURS`, `SESSION_IDLE_HOURS`, `PWA_CSP_MODE`, `MODULES_DISABLED`, Aufbewahrungsfristen (`*_RETENTION_DAYS`), `NOTIFICATIONS_ENABLED`, `WEB_PUSH_ENABLED` | Bleiben in der `.env`; das Backend hat noch keine Einstellungen in der Datenbank. `settings.sh set` ändert sie geprüft |
| Fest im Code / Standard | `DB_POOL_*`, `DB_KEEPALIVE_SECONDS`, `HSTS_MAX_AGE_SECONDS`, `MAINTENANCE_INTERVAL_MINUTES`, `IMPORT_JOB_TIMEOUT_HOURS`, `STORAGE_ORPHAN_GRACE_HOURS`, `LOG_TIMESTAMPS`, `WEBAUTHN_RP_NAME`, `STORAGE_LOCAL_ROOT` | Standard im Backend; nur bei Bedarf per `settings.sh set` |
| Abgeleitet | `WEBAUTHN_RP_ID`, `WEBAUTHN_ORIGIN`, `PUBLIC_BASE_URL`, `*_ENABLED` der optionalen Blöcke | aus Domain bzw. gesetzten Werten |
| Betrieb | `BACKEND_REPLICAS`, `BACKEND_PLACEMENT`, `TRUSTED_PROXY_HEADER`, `PUSH_ALLOWED_HOSTS` | Standard; `setup.sh`/`settings.sh apply` erhalten laufendes Image und Replikazahl |
| Platzierung und Sonderdienst | `PLACEMENT_CONSTRAINT_1`, `PLACEMENT_CONSTRAINT_2`, `PLACEMENT_CONSTRAINT_3`, `PLACEMENT_SPREAD`, `PINNED_NODE`, `PINNED_REPLICAS`, `EXCLUDE_LABEL` | Nur per `settings.sh set` bzw. von Hand in der `.env`; `update.sh` meldet Platzierungs-Drift. Keine Abfrage, nur für Mehrknoten-Cluster nötig |
| Speicher (S3) | `STORAGE_S3_ALLOWED_HOSTS` | Nur bei Bedarf: erlaubte S3-Hosts; `settings.sh set` |
| Betriebswerte mit Standard | `DB_POOL_CONNECTIONS_PER_LOOP`, `DB_POOL_TIMEOUT_SECONDS`, `GROUPS_RETENTION_DAYS`, `MCP_AUDIT_RETENTION_DAYS` | Standard im Backend; nur bei Bedarf per `settings.sh set` |
| Anmeldung (OIDC) | `OIDC_ISSUER`, `OIDC_CLIENT_ID`, `OIDC_NAME`, `OIDC_SCOPES` | Teil des optionalen OIDC-Blocks (Abfrage nur bei „ja“) |
| Secret-Namen | `SECRET_DB_PASSWORD_NAME`, `SECRET_STORAGE_KEY_NAME`, `SECRET_VAPID_KEY_NAME`, `SECRET_SMTP_PASSWORD_NAME`, `SECRET_OIDC_CLIENT_SECRET_NAME`, `SECRET_APNS_KEY_NAME` | Standard `tt_*`; `setup.sh` übernimmt vorhandene (auch umbenannte) Namen, `settings.sh secret-rotate` trägt den neuen Zeitstempel-Namen ein. Nicht von Hand ändern |
| Veraltet | `stack.env` (erste Fassung von `setup.sh`) | wird nach `.env` umgezogen, Original als `stack.env.legacy` |

Die Spalte „Behandlung“ ist der heutige Stand. Was später in einer Betriebs-Oberfläche stehen soll (Einstellungen in der Datenbank wie bei Todolino), steht auf der Folgekarte „Betriebs-Einstellungen in der Oberfläche“ im Todolino-Projekt Timetrack; bis dahin gilt die `.env`.

### Einstellungen ändern und Secrets rotieren (`settings.sh`)

```sh
./settings.sh show                                  # Einstellungen und Zustand aller Secrets (nur Namen, nie Werte)
./settings.sh set PUBLISHED_PORT=19090 SMTP_HOST=smtp.example.org   # geprüfte Änderung (nur Variablen, die stack.yaml liest)
./settings.sh apply                                 # ausrollen; laufendes Image und Replikazahl bleiben
./settings.sh secret-rotate smtp                    # neues Passwort eingeben (versteckt), ausrollen, altes Secret entfernen
./settings.sh secret-rotate apns --value-file AuthKey_XXXX.p8
./settings.sh secret-rotate db                      # Hinweis auf ALTER USER, dann ausrollen
./settings.sh secret-rotate vapid --yes             # neuer Zufallsschlüssel (Push-Abos werden ungültig)
./settings.sh secret-rotate storage --accept-data-loss
```

Docker-Secrets sind unveränderlich. Die Rotation legt `<Name>_<UTC-Zeitstempel>` an, trägt den Namen in die `.env` ein (`SECRET_*_NAME`), rollt aus, wartet auf das Backend und entfernt danach das alte Secret (nur wenn es nicht mehr benutzt wird; sonst Hinweis). Schlägt das Ausrollen fehl, zeigt die `.env` wieder auf das alte Secret, der alte Stand wird erneut ausgerollt und das neue Secret entfernt; bleibt es trotzdem im Swarm (weil es noch in Benutzung ist), sagt das Skript das ausdrücklich („NOCH VORHANDEN“) und nennt den Befehl zum Entfernen. Der Pfad im Container (`/run/secrets/tt_...`) bleibt gleich. Bei `db` muss das neue Passwort auch in der Datenbank gesetzt werden (`ALTER USER`); das Skript nennt den Befehl ohne den Wert und wartet im Terminal darauf.

**APNs-Push für die Apple-Apps (optional, ADR-0030).** Ohne diese Schritte bleibt APNs aus (`apnsAvailable:false`), das ist der Normalfall. Aktivieren:

1. Den `.p8`-Schlüssel im Apple-Developer-Konto erzeugen (APNs-Schlüssel) und als Datei sicher ablegen; Key-ID und Team-ID notieren. Den Schlüssel nie ins Repository legen.
2. `./settings.sh set APNS_KEY_ID=… APNS_TEAM_ID=… APNS_BUNDLE_IDS=com.example.timetrack` (je 10 Zeichen für Key-ID und Team-ID, Bundle-IDs kommagetrennt); alle vier Werte inklusive Schlüssel sind nötig. Unvollständig: im automatischen Modus (`APNS_ENABLED` leer) bleibt APNs aus und das Log warnt mit den fehlenden Variablen; mit `APNS_ENABLED=true` startet das Backend nicht und nennt sie.
3. `./settings.sh secret-rotate apns --value-file /pfad/AuthKey_XXXX.p8` (ersetzt den Platzhalter und rollt aus). Die Datei danach löschen.
4. Prüfen: der Administrator sieht unter „Push (Apple)“ (`/admin/apns`) die Einstellungen und kann die Verbindung zu Apple prüfen; außerdem `GET /api/v1/push/config` meldet `apnsAvailable:true` (angemeldete Sitzung). Eine echte Zustellung braucht ein Gerät (Prüfung mit dem Apple-Repository).

**VAPID-Schlüssel**: Das Backend bringt keinen Befehl dafür mit (die CLI kennt nur `serve`, `migrate`, `bootstrap-admin`, `maintenance`).
Das Skript erzeugt ihn mit dem dokumentierten openssl-Verfahren: `openssl ecparam -name prime256v1 -genkey -noout | openssl ec -outform DER | tail -c +8 | head -c 32 | base64 | tr '+/' '-_' | tr -d '=\n'`
(roher Skalar, 43 Zeichen Base64url ohne Padding). Der öffentliche Schlüssel ergibt sich daraus; die PWA holt ihn über `GET /api/v1/push/config`.

## 5. Port und Netzwerk

> **Ohne Swarm?** Für einen einzelnen Server gibt es eine einfache Variante: [`deploy/compose/`](../deploy/compose/README.md) (Compose-Datei, `.env.example`, `init-secrets.sh`, optional eine gebündelte MariaDB).

> **Dateispeicher:** Standard ohne Volumes: Dateien in der Datenbank (oder S3). Für lokale Dateiablage enthält `stack.yaml` einen auskommentierten Volume-Block (Dienst und Ende der Datei), dazu `BACKEND_PLACEMENT` auf einen festen Knoten setzen.

Der Stack veröffentlicht den Port des Backends auf **jedem Swarm-Knoten** (Routing Mesh, `mode: ingress`, Standard `PUBLISHED_PORT=18080`). Jeder Knoten leitet an ein gesundes Replikat weiter, egal auf welchem Knoten es läuft. Ein vorab angelegtes Netz ist **nicht** nötig: der Stack legt sein eigenes Overlay-Netz `timetrack_internal` an (Name = Stack-Name + `_internal`, `attachable`). Migration, Backend und `backend-pinned` hängen daran. Der veröffentlichte Port läuft nicht darüber, sondern wie bisher über das `ingress`-Netz. Bestehende Installationen: [einmalige Umstellung](#einmalige-umstellung-auf-das-netz-timetrack_internal).

- Der Reverse Proxy (außerhalb oder innerhalb von Swarm) verbindet sich mit `http://<Knoten-IP>:18080` (mehrere Knoten: als Upstream-Liste oder über eine virtuelle IP).
- **Firewall (Pflicht):** Erlauben Sie den Port nur Ihrem Proxy. Wer ihn direkt erreicht, kann `X-Forwarded-For` fälschen und damit alle Adresszähler umgehen (siehe [Reverse Proxy und TLS](installation/proxy.md#trusted-proxy-cidrs-bestimmen)).
- Das Subnetz für `TRUSTED_PROXY_CIDRS` ist hier das des `ingress`-Netzes ([Reverse Proxy und TLS](installation/proxy.md#trusted-proxy-cidrs-bestimmen)):

```sh
docker network inspect ingress --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}'
```

Läuft der Proxy als Dienst im selben Swarm, kann er statt des veröffentlichten Ports das Stack-Netz nutzen:

```sh
docker service update --network-add timetrack_internal <proxy-dienst>   # dauerhaft auch in dessen Stack-Datei eintragen
docker network inspect timetrack_internal --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}'   # für TRUSTED_PROXY_CIDRS
```

Ziel im Proxy ist dann `http://timetrack_backend:8080`, und `TRUSTED_PROXY_CIDRS` ist das Subnetz von `timetrack_internal` (nicht das von `ingress`). Hängen weitere Container in diesem Netz, vertraut das Backend auch ihnen. Ein eigenes Netz nur zwischen Proxy und Backend geht per Overlay (`override.example.yaml`, `networks: [proxy]`, zusätzlich zu `internal`).

## 6. Variablen eintragen (`.env`)

Alle Variablen mit Pflicht/optional, Standardwert und Bedeutung stehen in der **[Konfigurationsreferenz](installation/konfiguration.md)**. Für den Swarm gilt zusätzlich: Öffne `.env` (Vorlage `.env.example`) und ersetze die Beispielwerte; **Pflicht** sind die ersten Zeilen (`TIMETRACK_IMAGE`, `DB_HOST`, `PUBLIC_BASE_URL`, `WEBAUTHN_RP_ID`, `WEBAUTHN_ORIGIN`); `VAPID_SUBJECT` sollte gesetzt sein (sonst bleibt Web Push aus). Jede Variable des Backends ist in der Vorlage enthalten und wird immer durchgereicht; **leer bedeutet „nicht gesetzt“**. Optionale Funktionen (SMTP, OIDC, APNs, Web Push, Apple-App-IDs) haben je einen Schalter `<FUNKTION>_ENABLED` (`true` = muss laufen, sonst Startfehler; `false` = aus; leer = automatisch an, wenn die Pflichtwerte gesetzt sind). Das Backend loggt beim Start eine Übersicht aller Funktionen (an/aus und warum, ohne Geheimnisse). Die Datei wird von der Shell eingelesen (`set -a; . ../../.env; set +a`): keine Leerzeichen um `=`, Werte mit Leerzeichen in Anführungszeichen. Das Backend loggt bei ungültiger Konfiguration einen Fehler mit dem Namen der Variable (z. B. `Invalid configuration for WEBAUTHN_RP_ID: must be a lowercase hostname`) und startet nicht.

Dateispeicher in der Datenbank: Der Stack hat **keine Volumes**. Hochgeladene Dateien liegen in der Datenbank (und damit im DB-Backup). Stelle nach dem ersten Login im Admin-Bereich bei den Speicherregeln „alles → Datenbank“ ein und setze ein globales Upload-Limit (Beispiel: 50 MiB). Die Speicherart „Lokal“ steht im Stack nicht zur Verfügung (kein beschreibbarer Pfad, Root-Dateisystem schreibgeschützt); S3 ist über den Admin-Bereich weiterhin möglich.

## 7. Erstes Deployment

Reihenfolge: **Migration → Dienst → Gesundheitsprüfung.** Swarm kennt keine Reihenfolge zwischen Diensten, deshalb startet das Backend zuerst mit 0 Replikaten.

```sh
cd ~/timetrack-deploy/deploy/swarm
set -a; . ../../.env; set +a

# 1. Darstellung prüfen (bereitet nichts vor; fehlende Pflichtvariablen werden benannt)
docker stack config -c stack.yaml > /dev/null && echo "Konfiguration ok"

# 2. Deployen mit 0 Backend-Replikaten: nur der Migrationsjob läuft
BACKEND_REPLICAS=0 docker stack deploy --with-registry-auth -c stack.yaml timetrack

# 3. Auf den Migrationsjob warten und prüfen
docker service ps timetrack_migrate                 # erwartet: Complete
docker service logs timetrack_migrate               # je Migration eine Zeile "Finished prepare"; keine Passwörter

# 4. Backend starten
docker service scale timetrack_backend=1
docker service ps timetrack_backend                 # erwartet: Running (nach ca. 30 s "healthy")
docker service logs --tail 50 timetrack_backend
```

Schlägt der Migrationsjob fehl (`Failed`, `Rejected`): `docker service logs timetrack_migrate`. Häufig: DB nicht erreichbar, TLS-Fehler, fehlende Rechte ([Probleme und Lösungen](installation/probleme.md)). Nach der Korrektur den Job erneut starten: `docker service update --force timetrack_migrate`.

Wichtig: `docker stack deploy` setzt `replicas` aus der Datei zurück. Wenn Sie später erneut deployen, ohne `BACKEND_REPLICAS` zu setzen, gilt der Wert aus `.env` (hier `1`).

Gesundheit des Dienstes (der Container-Healthcheck ruft `/ready` auf: Datenbank erreichbar und alle Migrationen angewendet):

```sh
docker ps --filter name=timetrack_backend --format '{{.Names}} {{.Status}}'        # (healthy)
docker exec "$(docker ps -q -f name=timetrack_backend)" curl -fsS http://127.0.0.1:8080/ready
docker exec "$(docker ps -q -f name=timetrack_backend)" curl -fsS http://127.0.0.1:8080/health
```

(`docker exec` und `docker ps` zeigen nur Container des **eigenen** Knotens.)

## 8. Reverse Proxy

Ausgelagert auf die Seite **[Reverse Proxy und TLS](installation/proxy.md)**: Anforderungen, Beispiele für Caddy, nginx und Traefik.

## 9. `TRUSTED_PROXY_CIDRS` bestimmen

Ausgelagert auf die Seite **[Reverse Proxy und TLS](installation/proxy.md#trusted-proxy-cidrs-bestimmen)**.

**Pflicht (SEC-01):** `TRUSTED_PROXY_CIDRS` setzen **und** den veröffentlichten Port per Knoten-Firewall ausschließlich dem Proxy öffnen. Beides gehört zusammen: Ohne gesetzte Liste teilen alle Clients eine Adresssperre; mit Ingress-Netz in der Liste, aber offenem Port, kann jeder Absender seine Adresse per `X-Forwarded-For` fälschen (Routing Mesh). Der Prüfschritt steht in [Betrieb](BETRIEB.md), Abschnitt 6, Schritt 4.

## 10. Passkeys und Domainregeln

- Passkeys sind an die **RP-ID** gebunden (`WEBAUTHN_RP_ID`, hier `timetrack.example.org`). Ein späterer Wechsel macht alle Passkeys unbrauchbar; Konten müssen dann über die Wiederherstellung neue Passkeys anlegen. Passkeys der Testinstanz (`timetracker-test...`) sind nicht übertragbar (ADR-0015).
- `WEBAUTHN_ORIGIN` muss exakt die Adresse sein, die der Browser anzeigt (`https://timetrack.example.org`, kein Pfad, kein abschließender Schrägstrich nötig, kein Port außer dem Standard). Abweichungen (www-Präfix, anderer Port, `http`) führen zu Fehlern bei der Passkey-Anmeldung.
- Das Backend akzeptiert zusätzlich `https://<RP-ID>` als Origin für native Apple-Clients (nur wenn die RP-ID einen Punkt enthält). Mehr nicht (keine Subdomains, keine Ports).
- Zugriff nur über HTTPS. Der Browser verweigert Passkeys auf HTTP und in eingebetteten Frames anderer Domains.
- Die RP-ID darf kürzer sein als der Host (z. B. `example.org`, dann gelten Passkeys auch für Subdomains). Das ist hier **nicht** vorgesehen; bleiben Sie bei der vollen Domain.

## 11. Apple App Site Association (iOS/macOS-App)

Voraussetzungen: öffentlich erreichbare Domain mit gültigem TLS-Zertifikat und `APPLE_APP_IDS` gesetzt. Die Datei erzeugt das Backend (keine Datei auf dem Server pflegen):

```json
{"webcredentials":{"apps":["ABCDE12345.com.example.timetrack"]}}
```

Team-ID: im Apple-Entwicklerkonto unter „Membership“ (10 Zeichen, Großbuchstaben/Ziffern). **Hinweis aus ADR-0015**: Mit einem *persönlichen* Entwicklerteam sind Associated Domains (damit Passkeys in den Apps) nicht möglich; dafür ist das bezahlte Apple Developer Program nötig. Der Server kann die Datei trotzdem schon ausliefern.

Prüfen (von einem Rechner im Internet):

```sh
# 1. Direkt, ohne Redirect: erwartet HTTP/2 200, content-type: application/json, Body wie oben
curl -sSI https://timetrack.example.org/.well-known/apple-app-site-association
curl -sS  https://timetrack.example.org/.well-known/apple-app-site-association; echo

# 2. Apples CDN (so lädt iOS die Datei tatsächlich): erwartet 200 und denselben Inhalt
curl -sSI https://app-site-association.cdn-apple.com/a/v1/timetrack.example.org
curl -sS  https://app-site-association.cdn-apple.com/a/v1/timetrack.example.org; echo
```

- 404 vom Server: `APPLE_APP_IDS` leer oder Stack nicht neu ausgerollt.
- Weiterleitung (301/302): Der Proxy leitet um (z. B. HTTP→HTTPS am falschen Pfad, `www`, SPA-Fallback). Apple folgt keinen Weiterleitungen.
- Die CDN-Anfrage scheitert (404/Zeitüberschreitung), obwohl der Server antwortet: Die Domain ist nicht öffentlich erreichbar, Firewall/Geo-Block, ungültiges oder selbstsigniertes Zertifikat, oder die CDN hat noch keinen Stand: Apple aktualisiert den Cache nicht sofort (Stunden bis Tage). Der Server sendet `Cache-Control: public, max-age=3600`.
- Auf Entwicklungsgeräten kann `webcredentials:timetrack.example.org?mode=developer` die CDN umgehen (Entwicklermodus des Geräts nötig, ADR-0015).

## 12. Erster Administrator

Nach grünem Healthcheck und funktionierendem Proxy: `bootstrap-admin` erzeugt **einen** Einladungslink für die Admin-Rolle (72 Stunden gültig, einmalig, nur der Hash wird gespeichert). Er klappt nur, solange **noch kein Konto existiert**; ein erneuter Aufruf macht frühere, unbenutzte Bootstrap-Links ungültig.

Der Link ist ein Zugang zum Admin-Konto. Wer ihn zuerst öffnet, wird Admin. Behandeln Sie ihn wie ein Passwort: nur im Terminal anzeigen, nicht in Tickets, Chats, Logs oder Shell-Verlauf ablegen, unmittelbar im Browser öffnen und dort den Passkey registrieren.

Auf dem Knoten, der das Backend ausführt (der laufende Container hat die Secrets bereits eingehängt; `docker exec` startet einen neuen Prozess im selben Container, der Einstiegspunkt liest die Secrets wie beim normalen Start):

```sh
docker exec -it "$(docker ps -q -f name=timetrack_backend | head -n 1)" \
  /app/docker-entrypoint.sh bootstrap-admin --env production
```

Ausgabe: `https://timetrack.example.org/invite/<token>`. Link im Browser öffnen, Anzeigenamen und Passkey anlegen (siehe Wiederherstellungsoption in der PWA wählen).
Der Befehl schreibt den Link nur auf die Konsole; das Backend protokolliert Einladungs-URLs nicht. Dieser Weg ist **nicht auf einem echten Swarm erprobt**; im Compose-Betrieb ist `docker compose run --rm --no-deps -T backend bootstrap-admin --env production` belegt (mit dem Image und der gebündelten Datenbank geprüft).

**Wichtig:** `docker exec … bootstrap-admin` (ohne `/app/docker-entrypoint.sh`) schlägt fehl mit `executable file not found in $PATH`, weil `bootstrap-admin` ein Unterbefehl des Einstiegspunkts ist, keine Programmdatei. Der Einstiegspunkt muss mit angegeben werden, oder man nutzt `docker compose run`.

Alternative, wenn das Backend nicht läuft oder auf einem anderen Knoten: einen einmaligen Dienst starten, der das Secret einhängt (Link steht dann in `docker service logs`; danach sofort den Dienst entfernen):

```sh
docker service create --name tt-bootstrap --restart-condition none \
  --secret tt_db_password \
  -e DATABASE_DRIVER=mariadb -e DB_HOST="$DB_HOST" -e DB_PORT="${DB_PORT:-3306}" -e DB_NAME="${DB_NAME:-timetrack}" \
  -e DB_USER="${DB_USER:-timetrack}" -e DB_TLS="${DB_TLS:-required}" -e DB_PASSWORD_FILE=/run/secrets/tt_db_password \
  -e PUBLIC_BASE_URL="$PUBLIC_BASE_URL" -e WEBAUTHN_RP_ID="$WEBAUTHN_RP_ID" -e WEBAUTHN_ORIGIN="$WEBAUTHN_ORIGIN" \
  "$TIMETRACK_IMAGE" bootstrap-admin --env production
docker service logs tt-bootstrap          # Link kopieren
docker service rm tt-bootstrap            # entfernt auch die Logs
```

Danach: weitere Personen lädt der Admin in der PWA ein (Registrierung nur per Einladung).

## 13. Updates und Rollback

Kurzfassung mit Compose und Swarm: [Aktualisieren und Migrationen](UPDATE.md). Vorher ein Backup (Abschnitt 14).

```sh
cd ~/timetrack-deploy/deploy/swarm
set -a; . ../../.env; set +a
export NEUES_IMAGE=ghcr.io/OWNER/timetrack-backend:1.1.0    # neue Version; in .env nachführen

# 1. Migration zuerst (idempotent; ohne offene Migrationen passiert nichts)
docker service update --force --image "$NEUES_IMAGE" timetrack_migrate
docker service ps timetrack_migrate                          # Complete abwarten; bei Fehler: Logs lesen, NICHT weitermachen

# 2. Backend aktualisieren (Rolling Update, start-first, Rollback bei Fehlschlag)
docker service update --with-registry-auth --image "$NEUES_IMAGE" timetrack_backend
docker service ps timetrack_backend
```

Oder: `TIMETRACK_IMAGE` in `.env` ändern, `docker stack deploy ...` erneut ausführen (Migrationsjob **vor** dem Backend abwarten; mit `BACKEND_REPLICAS=0` beginnen, wenn das Schema geändert wird).

Verhalten: Das neue Backend wird erst „healthy“, wenn `/ready` 200 liefert (Datenbank erreichbar, alle Migrationen angewendet). Ohne vorherige Migration bleibt es ungesund; `update_config` rollt automatisch zurück (`failure_action: rollback`, 60 s Beobachtung). Tritt das ein, ist der Dienst auf der alten Version geblieben.

Manueller Rollback des Images: `docker service rollback timetrack_backend`. **Das Schema wird nicht zurückgerollt.** Ein Rückgang auf eine ältere Version nach einer angewendeten Migration ist nur sicher, wenn die Migration abwärtskompatibel war (nicht zugesichert); im Zweifel Restore aus dem Backup vor Schritt 1 (BETRIEB.md [Eigene MariaDB](installation/mariadb.md)). Bei Migrationen mit zerstörenden Änderungen (Release-Hinweise lesen) das Backend vorher auf 0 skalieren: `docker service scale timetrack_backend=0`.

**`update.sh` im Alltag (ab Version 2).** `update.sh --status` zeigt Stand (`.env` gegen laufendes Image), Replikas, Rollout, Migrationsdienst und `/ready`/`/health` und endet mit Exit 1, wenn etwas nicht stimmt. `--dry-run` ändert nichts (nur lesende `docker`-Aufrufe) und meldet auch einen fehlenden Migrationsdienst. `--rollback` stellt das Backend auf das Image aus `.env.bak` zurück (oder `--tag`), ohne das Schema anzufassen; die vorherige `.env` wird dabei zur neuen `.env.bak`, ein zweiter `--rollback` geht also wieder vor. `UPDATE_BACKUP_CMD='<Befehl>'` führt vor der Migration einen Sicherungsbefehl aus (Fehlschlag bricht ab). Jeder Lauf hängt eine Zeile an `update-history.log` neben der `.env` an. **Das Skript endet nie still:** bei jedem Abbruch steht eine deutsche Meldung mit Schritt, Befehl, Zeile und Exit-Code da, gefolgt von Hinweisen.

**Dienst `timetrack_migrate` fehlt** (zum Beispiel weil er hing und gelöscht wurde): Version 1 des Skripts beendete sich dann ohne Meldung nach Schritt 3/6 (siehe `docs/handoffs/UPDATE-V2.md`). Ab Version 2 erkennt `update.sh` den fehlenden Dienst vor dem Schreiben der `.env` und stellt ihn in Schritt 4 per `docker stack deploy -c stack.yaml` wieder her, mit Image und Replikazahl des laufenden Backends (das Backend ändert sich dadurch nicht, außer die `.env` enthält sonst Änderungen an der Stack-Konfiguration). Manuell auf dem Manager (ohne neues Skript):

```sh
cd ~/timetrack-deploy/deploy/swarm
set -a; . ../../.env; set +a
export TIMETRACK_IMAGE="$(docker service inspect timetrack_backend --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}' | sed 's/@sha256:.*//')"
export BACKEND_REPLICAS="$(docker service inspect timetrack_backend --format '{{.Spec.Mode.Replicated.Replicas}}')"
docker stack deploy --with-registry-auth --resolve-image never -c stack.yaml timetrack   # legt timetrack_migrate neu an
docker service ps timetrack_migrate                                                      # Complete abwarten
```

**`update.sh` hängt oder bricht ab (Fehlersuche beim Update).** Das Skript begrenzt jeden Abschnitt (Migration 300 s, Rollout 600 s, jeder einzelne `docker`/`curl`-Aufruf 60 s bzw. 30 s; über `MIGRATE_TIMEOUT` und `ROLLOUT_TIMEOUT` in Sekunden anpassbar) und zeigt bei Fehlschlag `docker service ps --no-trunc`, die letzten Logzeilen und Rückfallbefehle. Ein zweiter Lauf, auch von einem anderen Manager, wird durch die Deploy-Sperre (Swarm-Config `<Stack>_deployment-lock`, [Betrieb](BETRIEB.md#deploy-sperre)) verhindert, weil jeder Lauf den Migrationsjob **neu startet** (`service update --force`): Der Dienst `timetrack_migrate` erscheint im Log also nach jedem Skriptlauf erneut, auch wenn „No new migrations.“ gemeldet wird; Swarm startet einen fertigen Job nicht von selbst neu (`replicated-job`, `restart_policy: none`). Diagnose auf dem Manager:

```sh
docker service ps timetrack_migrate --no-trunc          # Complete? oder Running trotz fertigem Log
docker service inspect timetrack_migrate --format '{{json .JobStatus}} {{json .Spec.TaskTemplate.ForceUpdate}}'
docker service logs --tail 50 timetrack_migrate
docker service inspect timetrack_backend --format '{{json .UpdateStatus}}'
docker service ps timetrack_backend --no-trunc          # Tasks "Starting"/"Unhealthy"? Ursache bei Rollout-Timeout
docker service logs --tail 100 timetrack_backend        # /ready 503, Pool-Zeitüberschreitungen
```

Abbrechen: `Strg+C` beendet nur das Skript (es zeigt dann die Hinweise); Swarm führt Job und Rolling Update weiter. Läuft die Migration dabei noch, bleibt die Deploy-Sperre stehen, bis sie beendet ist und freigegeben wurde. Ein laufendes Rolling Update stoppt oder macht man rückgängig mit `docker service rollback timetrack_backend`; die alte Image-Zeile steht in `.env.bak`. Zeigt `timetrack_migrate` dauerhaft `Running`, obwohl das Log „No new migrations.“ meldet, hängt der Prozess beim Beenden: `docker service rm timetrack_migrate` ist unkritisch (der Job hält keine Daten; die Migration ist durch), danach `docker stack deploy` mit der aktuellen `.env` legt ihn neu an, oder das Backend mit `update.sh --skip-migrate --tag <Tag> --yes` ausrollen, nachdem `/ready` des laufenden Backends bzw. das Migrationslog die aktuelle Schemaversion bestätigt. Schlägt das Rollout fehl, obwohl die Migration lief, liegt es fast immer an `/ready` (Datenbank nicht erreichbar, Pool-Zeitüberschreitungen im Backend-Log).

PWA aktualisieren: Die PWA ist Teil des Images, ein Update ist ein neues Image-Tag. In GitHub baut der Docker-Workflow die PWA aus dem Repository `timetrack-pwa` (Referenz: Repository-Variable `PWA_REF`, Standard `main`); für eine neue PWA-Version den Workflow neu starten (Push auf `main`, Tag `v*` oder manuell) und das neue Tag wie ein Backend-Update ausrollen (Abschnitt oben). Browser und Service Worker holen die neue Version beim nächsten Besuch.

**Hinweis zum Update auf Vertrag 0.43.0 (SEC-15b):** Das Sitzungscookie heißt bei HTTPS jetzt `__Host-tt_session`; alle Nutzer müssen sich einmalig neu anmelden (kein Datenverlust, Sitzungen unter dem alten Namen werden bewusst nicht mehr akzeptiert). Native Apps benötigen die passende App-Version. Der Reverse Proxy darf `Set-Cookie` nicht umschreiben (`Domain`/`Path`).

### Einmalige Umstellung auf das Netz `timetrack_internal`

Betrifft jede Swarm-Installation, die vor dem 30.12.2026 eingerichtet wurde. Bisher hingen die Dienste im Standardnetz `timetrack_default`, neu in `timetrack_internal`. Docker ersetzt dabei die Netzzuordnung der Dienste und startet alle Backend-Replikate nacheinander neu.

**Was das für die Erreichbarkeit heißt**

| Weg des Proxys zum Backend | Unterbrechung | `TRUSTED_PROXY_CIDRS` |
|---|---|---|
| veröffentlichter Port (`<Knoten-IP>:18080`, Standard) | kurz; das neue Replikat startet, bevor das alte endet. Messwert siehe unten | unverändert (`ingress`-Netz) |
| Proxy als Dienst im Swarm in `timetrack_default` | **ab dem Deploy, bis der Proxy in `timetrack_internal` hängt (Schritt 4): gemessen 162 s, also knapp 3 Minuten** | neu: Subnetz von `timetrack_internal` |

Messwert (Swarm-Test in Actions, ein Replikat, Update von 0.2.0, 30.12.2026): 312 Anfragen im Abstand von 0,5 s an den veröffentlichten Port während des Updates, jede mit 200 beantwortet. Ein echter Server kann abweichen.

Messwert Proxy als Dienst im Swarm (Wegwerf-Swarm, ein Knoten, Update von 0.2.0, 30.12.2026): **162 s** ohne Antwort über den Proxy. Schritt 4 lief dabei direkt nach dem Ende von `update.sh`; wer ihn später ausführt, ist entsprechend länger nicht erreichbar.

Trotzdem ein ruhiges Zeitfenster wählen. Umgestellt wird bei **jedem** Stack-Deploy mit der neuen `stack.yaml`, also auch durch `settings.sh apply` oder `setup.sh`, nicht nur durch `update.sh`.

**Schritte**

1. Sicherung (Abschnitt 14) und neue Deploy-Dateien holen (`git pull --ff-only` im Deploy-Verzeichnis).
2. Eigene `override.yaml` prüfen: Ein Eintrag für das Netz `default` (etwa ein umbenanntes externes Netz für Proxy oder Datenbank) gilt für die Dienste **nicht mehr**. Dann das Netz am Dienst nennen (`networks: [<name>]`).
3. `./update.sh --apply-stack-drift`. Ohne diesen Schalter bricht `update.sh` mit „Netzwerkzuordnungen weichen ab“ ab und ändert nichts.
4. Nur Proxy im Swarm: `docker service update --network-add timetrack_internal <proxy-dienst>` (auch in der Stack-Datei des Proxys eintragen), Subnetz in `TRUSTED_PROXY_CIDRS` setzen (Abschnitt 5), dann `./settings.sh apply`.
5. Prüfen:
   - `./update.sh --status` meldet „Keine Konfigurationsdrift“.
   - Auf einem Knoten: `curl -fsS http://127.0.0.1:18080/ready` (Port = `PUBLISHED_PORT`) antwortet mit `{"status":"ok"}`.
   - Durch den Proxy: `https://<domain>/` im Browser öffnen und anmelden.

   `https://<domain>/ready` und `/health` antworten mit 404, wenn der Proxy sie wie in der [Proxy-Anleitung](installation/proxy.md) nicht öffentlich weiterreicht. `./update.sh --status` meldet dann zu beiden Adressen „antwortet nicht mit 2xx“, zählt 2 Probleme und endet mit Fehlercode. Auch `update.sh` selbst zeigt am Ende eines Updates oder Rollbacks für beide Adressen 404 mit „noch nicht bereit“ bzw. „keine Antwort“. Das ist in diesem Fall erwartet.
6. Optional: das alte Netz entfernen (Docker tut das nicht selbst). Ein Proxy im Swarm hängt nach Schritt 4 noch darin, sonst scheitert der letzte Befehl mit „is in use by service“. Deshalb zuerst den Proxy lösen (auch in dessen Stack-Datei streichen; der Proxy startet dabei neu):

   ```sh
   docker service update --network-rm timetrack_default <proxy-dienst>   # nur Proxy im Swarm
   docker network rm timetrack_default
   ```

`./update.sh --rollback` setzt nur das Image zurück; das Netz bleibt `timetrack_internal`.

## 14. Backup und Restore

Verbindliche Beschreibung, Archivformat, Nachweise: [BETRIEB.md](BETRIEB.md) Abschnitte 1 bis 4. Kurzfassung für diese Installation:

1. **Backup-Benutzer** (nur lesen) in MariaDB: `CREATE USER 'ttbackup'@'192.0.2.%' IDENTIFIED BY '...' REQUIRE SSL; GRANT SELECT, SHOW VIEW, TRIGGER ON timetrack.* TO 'ttbackup'@'192.0.2.%';` (Rechtemenge nicht gegen den Produktionsserver geprüft; `mariadb-dump --single-transaction` braucht in der Regel `SELECT`).
2. **Datenbank** sichern (Host-Modus, Client `mariadb-dump` auf dem Backup-Host nötig, Passwort aus Datei):
   `DB_HOST=db.internal.example.test DB_USER=ttbackup DB_PASSWORD_FILE=/root/tt-backup-pw scripts/backup.sh --driver mariadb --db-name timetrack --out /backups`
3. **Dateien**: Liegen sie in der Datenbank (Empfehlung, Stack ohne Volumes), sind sie im Datenbank-Backup enthalten; `--local-files` entfällt. Nur wenn Sie den Stack selbst um einen Bind-Mount für die Speicherart „Lokal“ erweitern, gilt: das Backend speichert den **echten Pfad im Container** in der Datenbank, das Skript prüft gegen den Host-Pfad; nur mit identischem Pfad auf Host und Container sinnvoll, nicht erprobt.
4. **S3-Objekte** separat sichern (BETRIEB.md Abschnitt 2).
5. **Nicht im Archiv, getrennt aufbewahren**: `STORAGE_SECRET_KEY`, VAPID-Schlüssel, DB-Passwort, `.env`, Proxy-Konfiguration.
6. Archive verschlüsseln (`age`/`gpg`), außerhalb des Servers ablegen, zeitgesteuert (cron/systemd-Timer) laufen lassen. **Das Projekt liefert keinen Zeitplan.**
7. Restore: Backend auf 0 skalieren, `scripts/restore.sh` (Ziel-DB leer), mit den **ursprünglichen** Secrets und derselben `WEBAUTHN_RP_ID` wieder starten, bei neuerem Image zuerst die Migration. Mindestens einmal vorher auf einer Kopie üben.

## 15. Überwachung und Logs

- Logs: `docker service logs -f --tail 100 timetrack_backend` (JSON-Datei-Treiber mit Rotation 10 MiB × 5 je Dienst und Knoten). Für zentrale Logs den `logging:`-Block anpassen. Einladungs-URLs, Passwörter und Schlüssel werden nicht protokolliert.
- Zustand: `docker service ps timetrack_backend`, `docker service ls`, `docker inspect --format '{{json .State.Health}}' <container>`.
- Endpunkte: `GET /health` (Prozess lebt), `GET /ready` (Datenbank + Migrationen). Es gibt **keinen** `/metrics`-Endpunkt. Externe Überwachung (z. B. Uptime-Check auf `https://timetrack.example.org/` und die Startseite der PWA) einrichten.
- Wartungsjob: läuft im Backend alle `MAINTENANCE_INTERVAL_MINUTES` Minuten; einmalig manuell: `docker exec -it <container> /app/docker-entrypoint.sh maintenance --env production`.
- Ressourcen: Standardlimits 1 CPU / 768 MiB (Backend). Uploads bis 64 MiB werden im Speicher gesammelt; die Werte wurden unter Last nicht gemessen.

## 16. Modulschalter

`MODULES_DISABLED` (kommagetrennt) sperrt Funktionen für alle Konten: `reports` (Berichte/Berichtsheft), `planning`, `transfer` (Import/Export), `automation`, `mcp`, `groups` (öffentliche Umfragen und Bestellrunden per Link, ADR-0033). Gesperrte Module verschwinden in der PWA und antworten auf der API mit einem Fehler; Benutzer können Module zusätzlich für sich selbst abschalten (ADR-0012). Beispiel: Nur ohne KI-Anbindung `MODULES_DISABLED=mcp`. Ungültige Namen verhindern den Start. Änderung: `.env`, neu ausrollen.

## 17. Bekannte Lücken

Das ist der tatsächliche Stand, nicht das Wunschbild:

1. Stack und Anleitung sind **nicht auf einem echten Swarm** erprobt (`docker stack deploy`, Secrets-Einhängung, `replicated-job`, Rollback). Geprüft sind `docker stack config` und das Containerverhalten im Smoke-Test (BETRIEB.md Abschnitt 5.5).
2. Kein Test gegen einen echten Proxy (nginx/Traefik) und gegen die produktive MariaDB 12.3.3. Die Proxy-Beispiele sind nach Dokumentation geschrieben.
3. `DB_TLS=required` prüft das Zertifikat mit den Standard-CAs des Images; es gibt keine Variable für eine eigene CA oder zum Abschalten der Namensprüfung. Private CA: eigenes Image oder öffentliches Zertifikat.
4. `bootstrap-admin` per `docker exec`/`docker service create` auf einem echten Swarm nicht erprobt (Befehl selbst ist belegt).
5. Backup lokaler Dateien (nur bei selbst ergänztem Bind-Mount, Pfadabweichung Host/Container) nicht erprobt (Abschnitt 14). Zeitgesteuerte Backups, Verschlüsselung und S3-Backup gegen echtes S3 fehlen.
6. Docker-Secrets sind im Backend-Image über den Einstiegspunkt gelöst; das Backend selbst kennt `*_FILE` nicht. Eigene Aufrufe, die den Einstiegspunkt umgehen, bekommen die Secrets nicht.
7. Migrationen sind nicht auf Abwärtskompatibilität für Rolling Updates geprüft (BETRIEB.md Abschnitt 5.2). Schema-Rollback gibt es nur über Restore.
8. Kein `/metrics`, keine Alarmierung. Der Erinnerungs-Scheduler nutzt eine Lease (mehrere Replikate möglich), die Anmeldung wird durch eine globale `auth_lock` serialisiert.
9. Ressourcenlimits sind Startwerte ohne Lastmessung. amd64: nativer Build des aktuellen Stands nicht belegt (BETRIEB.md Abschnitt 7).
10. Associated Domains (Passkeys in den Apps) brauchen das bezahlte Apple Developer Program (ADR-0015); ein Test mit echten Geräten steht aus.

## 18. Fehlersuche

Ausgelagert auf die Seite **[Probleme und Lösungen](installation/probleme.md)** (alle Symptome, Ursachen und Abhilfen an einer Stelle).

## 19. Sicherheits-Checkliste

- [ ] Alle Secrets als Docker-Secrets (kein Passwort in `.env`, Image, Repository oder Shell-Verlauf); Wert-Dateien nach dem Anlegen gelöscht.
- [ ] `STORAGE_SECRET_KEY` und VAPID-Schlüssel im Passwortmanager gesichert (**Verlust des Speicherschlüssels macht verschlüsselte S3-Einstellungen unwiederbringlich**).
- [ ] DB-Benutzer nur für `timetrack.*`, Host eingeschränkt, `REQUIRE SSL`, starkes Passwort; MariaDB-Port nur aus dem Swarm erreichbar.
- [ ] Backup-Verfahren eingerichtet, Archive verschlüsselt und extern gelagert, Restore einmal geübt.
- [ ] Reverse Proxy: HTTPS, HSTS (das Backend sendet bei https-Basisadresse selbst `Strict-Transport-Security`, `HSTS_MAX_AGE_SECONDS`), HTTP→HTTPS, Upload-Limit 70m, Rate-Limit für `/api/v1/auth/`, `/oauth/`; `/health` und `/ready` nicht öffentlich.
- [ ] `TRUSTED_PROXY_CIDRS` **gesetzt** auf das Proxy-Netz (so eng wie möglich, ideal `/32`); Backend-Port **nicht** veröffentlicht oder per Firewall nur dem Proxy zugänglich; Prüfschritt mit gefälschtem `X-Forwarded-For` von einem fremden Rechner durchgeführt (Betrieb, Abschnitt 6). Keine Startwarnung zu `TRUSTED_PROXY_CIDRS` im Log.
- [ ] Firewall: nur 80/443 (und SSH) öffentlich; Swarm-Ports (2377, 7946, 4789) nicht aus dem Internet erreichbar.
- [ ] Image mit fester Version, aus vertrauenswürdiger Registry; Updates mit vorherigem Backup.
- [ ] Admin-Konto: mindestens zwei Passkeys auf getrennten Geräten, Wiederherstellungsoption bewusst gewählt, Konto nicht für die tägliche Arbeit verwenden, Einladungen nur an bekannte Personen.
- [ ] Bootstrap-Link nach Gebrauch nicht aufbewahrt.
- [ ] Nicht benötigte Module per `MODULES_DISABLED` gesperrt (z. B. `mcp`, wenn keine KI-Clients genutzt werden).
- [ ] Docker-Daemon-Zugriff (Gruppe `docker`/root) eingeschränkt: Wer Docker bedient, sieht alle Secrets.

## 20. Checkliste Go-Live

1. [ ] DNS `timetrack.example.org` zeigt auf den Proxy; Zertifikat gültig (`curl -I https://timetrack.example.org/`).
2. [ ] MariaDB: Datenbank und Benutzer angelegt, TLS-Verbindung getestet ([Eigene MariaDB](installation/mariadb.md)).
3. [ ] Secrets angelegt (`docker secret ls` zeigt drei bis fünf `tt_*`), Schlüssel gesichert (Abschnitt 4).
4. [ ] Proxy erreicht das Backend (veröffentlichter Port oder, als Dienst im Swarm, `timetrack_internal`); passendes Subnetz in `TRUSTED_PROXY_CIDRS` (Abschnitte 5, 9).
5. [ ] `.env` ausgefüllt; `docker stack config -c stack.yaml` ohne Fehler (Abschnitte 6, 7).
6. [ ] Image enthält die PWA (`docker run --rm --entrypoint ls IMAGE /srv/pwa` zeigt `index.html`); keine Volumes, keine Knotenbindung nötig.
7. [ ] Migrationsjob `Complete`, Backend `healthy`, `/ready` = 200 (Abschnitt 7).
8. [ ] Proxy-Konfiguration geladen: `https://timetrack.example.org/` zeigt die PWA, `/health` von außen nicht erreichbar.
9. [ ] AASA und Apples CDN geprüft, falls die App genutzt wird (Abschnitt 11).
10. [ ] Ersten Admin angelegt, Passkey registriert, zweiter Passkey/Gerät hinzugefügt (Abschnitt 12).
11. [ ] Speicherregel im Admin-Bereich gesetzt („alles → Datenbank“, Upload-Limit z. B. 50 MiB), Test-Upload; Push einmal abonniert und ausgelöst.
12. [ ] Rate-Limit-Test mit zwei Clients (BETRIEB.md Abschnitt 6).
13. [ ] Erstes Backup gelaufen und ein Restore auf einer Kopie geübt.
14. [ ] Update-Ablauf einmal trocken durchgegangen (Abschnitt 13), Rollback-Befehl notiert.
15. [ ] Überwachung/Alarm für `https://timetrack.example.org/` eingerichtet.
16. [ ] Offene Punkte aus Abschnitt 17 gelesen und akzeptiert.

### Konfigurationsdrift beim Update (ab update.sh 2.3.0)

Voraussetzung zusätzlich: `jq`. Das Skript rendert `stack.yaml`, die exportierte `.env` und alle `--stack-override`-Dateien mit `docker stack config`. Es vergleicht die Backend-Umgebungsvariablen einschließlich Werten, Secret-Namen samt Dateiziel/Rechten, Replikazahl und Netzwerkzuordnungen. Es zeigt ausschließlich Namen, keine Werte, auch bei normalen Variablen. Die gerenderte Konfiguration bleibt in einem privaten temporären Verzeichnis und wird beim Beenden entfernt. Fehlerdetails von Rendering und Deploy werden unterdrückt, da sie Zugangsdaten enthalten können.

```bash
deploy/swarm/update.sh --status
deploy/swarm/setup.sh --no-deploy         # falls externe Secrets fehlen (legt nur Fehlendes an)
# Stack und sämtliche Overlays vorher prüfen:
deploy/swarm/update.sh --apply-stack-drift --tag sha-6c074f7
```

Ohne `--apply-stack-drift` bricht das Update bei Drift vor Änderungen ab, auch mit `--yes` oder `--force`. Der explizite Abgleich nutzt denselben Stack-Deploy wie die Wiederherstellung des Migrationsdienstes, erhält das laufende Backend-Image inklusive Digest und die laufende Replikazahl und wartet mit der Rollout-Zeitgrenze. Danach folgt der normale Migrations-/Image-Ablauf; bei `--skip-migrate` wird nur die Migration übersprungen. Stack-Deploy betrifft auch andere Dienste sowie Ports, Mounts und sonstige Overlay-Einstellungen. Vorher sichern. Die `.env.bak` sichert das Image, kein vollständiger Konfigurations-Rollback.

Eine abweichende Replikazahl wird bewusst nur gemeldet und bleibt erhalten: `.env`/Overlay nachziehen oder separat skalieren, sonst meldet `--status` weiter Drift. Netzwerk-Aliasse, Treibereinstellungen, Configs, Ports und Mounts gehören nicht zum Driftvergleich. Secret-Inhalte werden weder gelesen noch verglichen; Secrets sind unveränderlich, Rotation erfolgt über neue Namen. Benutzerdefinierte Secret-Namen müssen existieren; `--add-only` erstellt die Standardplatzhalter, keine beliebigen Namen. Nicht replizierte Backend-Dienste und unlesbare Konfigurationen führen zum Abbruch. Den Netzabgleich prüft der Swarm-Test in Actions (`.github/workflows/swarm.yml`).
