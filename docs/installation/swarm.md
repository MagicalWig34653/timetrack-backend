# Docker Swarm (Cluster)

- **Wofür:** Timetrack als Swarm-Stack mit Docker-Secrets, Rolling-Updates und eigener MariaDB betreiben.
- **Voraussetzungen:** Docker mit aktivem Swarm (`docker info` zeigt `Swarm: active`), Zugriff auf einen Manager-Knoten, eine [vorbereitete MariaDB](mariadb.md), ein Reverse Proxy ([Reverse Proxy und TLS](proxy.md)), `openssl` und `curl`.
- **Dauer:** etwa 45 Minuten. Für einen einzelnen Server ist [Docker Compose](compose.md) einfacher.

Der Stack enthält keinen Datenbank-Container: Die MariaDB ist immer extern. Das Image enthält die Web-App; Dateien liegen standardmäßig in der Datenbank, deshalb braucht der Stack keine Volumes und keine feste Knotenbindung. Dies ist die Kurzfassung der Schritte; die ausführliche Referenz mit allen Hintergründen, Sicherheits- und Go-Live-Checkliste steht in der [Deployment-Anleitung](../DEPLOYMENT.md).

## 1. Dateien holen

Auf dem Manager-Knoten:

```sh
mkdir -p ~/timetrack-deploy && cd ~/timetrack-deploy
B=https://github.com/MagicalWig34653/timetrack-backend/raw/main/deploy/swarm
for f in stack.yaml lib.sh setup.sh settings.sh update.sh; do curl -fsSLO $B/$f; done
curl -fsSL -o .env.example $B/stack.env.example      # nur zum Nachlesen aller Variablen; setup.sh schreibt die .env selbst
chmod +x setup.sh settings.sh update.sh
```

## 2. Datenbank vorbereiten

Lege Datenbank und Benutzer an: [Eigene MariaDB vorbereiten](mariadb.md). Das Passwort erzeugt der nächste Schritt.

## 3. Einrichten mit `setup.sh`

```sh
./setup.sh --dry-run        # Probelauf: fragt alles ab, legt nichts an
./setup.sh                  # Einrichtung: fragt, legt Secrets an, schreibt .env, rollt aus
```

Das Skript fragt Datenbank, öffentliche Domain, Image, Proxy-Netz und optionale Blöcke (E-Mail, OpenID Connect, APNs) ab. **Alle Secrets gibst du direkt ein** (verdeckt, zweimal), auch das Datenbank-Passwort; es gibt keine Passwortdatei mehr. Zufallsschlüssel (`STORAGE_SECRET_KEY`, VAPID-Schlüssel) erzeugt das Skript selbst; mit `--save-generated VERZEICHNIS` legt es sie zusätzlich als 0600-Dateien für den Passwortmanager ab. Nicht gesetzte optionale Secrets werden als Platzhalter angelegt (Funktion aus). Vorhandene Secrets bleiben unverändert (Wiederholung ist gefahrlos).

Das Datenbank-Passwort muss mit dem `CREATE USER` aus [Eigene MariaDB vorbereiten](mariadb.md) übereinstimmen. Das Skript schreibt `.env` (Modus 600, enthält nur Secret-**Namen**, nie Werte), rollt zuerst mit 0 Replikaten aus, wartet auf den Migrationsjob, startet dann das Backend und prüft `/ready`. Ohne Rückfragen (Automatisierung): `--non-interactive --answers-file DATEI` (Werte `DB_PASSWORD=…`, `PUBLIC_DOMAIN=…`; Datei Modus 600). **Migration eines alten Servers:** eine vorhandene `.env` und die alten `tt_*`-Secrets (auch umbenannte) übernimmt `setup.sh` unverändert; die `.env` bleibt als `.env.legacy` liegen. Details: [Deployment-Anleitung](../DEPLOYMENT.md), Abschnitt 4.

Prüfen: `./settings.sh show` zeigt Secrets (ohne Werte) und Einstellungen.

## 4. Wichtig nach dem Einrichten

- **Pflicht:** `PUBLISHED_PORT` (Standard `18080`) ist über das Routing-Mesh auf **jedem Knoten** erreichbar. Öffne ihn per Firewall nur für den Reverse Proxy. Sonst kann jeder `X-Forwarded-For` fälschen (hinter dem Mesh sieht das Backend jede Verbindung mit einer `ingress`-Adresse und glaubt dem Header), und alle Adresszähler (Anmeldung, Wiederherstellung, Links) sind wirkungslos. Prüfschritt: [Betrieb](../BETRIEB.md), Abschnitt 6, Schritt 4.
- `TRUSTED_PROXY_CIDRS` ist **Pflicht** und beim Weg über den veröffentlichten Port das Subnetz des `ingress`-Netzes (nur zusammen mit der Firewall oben; ohne Eintrag teilen sich alle Clients eine Adresssperre). Ausnahme: Ein Proxy als Dienst im Swarm, der `http://timetrack_backend:8080` anspricht, braucht stattdessen das Subnetz von `timetrack_internal` ([Port und Netzwerk](../DEPLOYMENT.md#5-port-und-netzwerk)).

  ```sh
  docker network inspect ingress --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}'
  ```

- Einstellungen später ändern: `./settings.sh set KEY=WERT` und `./settings.sh apply`. Secrets rotieren: `./settings.sh secret-rotate smtp|oidc|apns|vapid|db|storage` (Docker-Secrets sind unveränderlich; das Skript legt ein neues Secret mit Zeitstempel an, stellt um und entfernt das alte). `storage` verlangt `--accept-data-loss`, weil das Backend keinen alten Schlüssel kennt.

Alle Variablen: [Konfigurationsreferenz](konfiguration.md). Beim Ausrollen setzt `setup.sh` die Replikazahl selbst richtig (0, Migration, dann `BACKEND_REPLICAS`). Schlägt die Migration fehl, hilft [Probleme und Lösungen](probleme.md); nach der Korrektur `docker service update --force timetrack_migrate`.

Prüfen (auf dem Knoten, auf dem das Backend läuft):

```sh
docker exec "$(docker ps -q -f name=timetrack_backend | head -n 1)" curl -fsS http://127.0.0.1:8080/ready
```

## 6. Reverse Proxy

Der Proxy verbindet sich mit `http://<Knoten-IP>:18080`. Beispiele für nginx, Traefik und Caddy: [Reverse Proxy und TLS](proxy.md).

## 7. Weiter

Ersten Admin anlegen und einrichten: **[Ersteinrichtung](ersteinrichtung.md)** (dort steht auch der Swarm-Befehl für `bootstrap-admin`).

## Aktualisieren

Sichern, dann Migration mit dem neuen Image, dann Backend wechseln: [Aktualisieren und Migrationen](../UPDATE.md).

## Grenzen

Stack und Anleitung sind nicht auf einem echten Swarm erprobt (geprüft sind `docker stack config` und das Containerverhalten). Die vollständige Liste: [Deployment-Anleitung](../DEPLOYMENT.md), Abschnitt 17.

## Betrieb mit mehreren Replikaten und Sticky Sessions

Das Backend ist zustandslos bis auf die Datenbank: Sitzungen, Ratenbegrenzung und Sperren liegen in der Datenbank. Mehrere Replikate (zum Beispiel 2) hinter einem Proxy funktionieren daher mit und ohne Sticky Sessions. Sticky Sessions sind nicht nötig, schaden aber nicht (zum Beispiel für Cache-Wärme). Wichtig: `TRUSTED_PROXY_CIDRS` muss das Netz enthalten, aus dem die Proxy-Verbindungen kommen, und jedes Replikat braucht denselben `STORAGE_SECRET_KEY` und dieselben VAPID-Schlüssel (Docker-Secrets).
