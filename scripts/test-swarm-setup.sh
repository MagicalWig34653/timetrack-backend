#!/usr/bin/env bash
# shellcheck disable=SC2319  # "cmd; ok name $?" is the assertion idiom of this file
# Throw-away Swarm acceptance for deploy/swarm/setup.sh and settings.sh: starts a docker-in-docker Swarm (its own daemon, the
# host Docker is not touched), a MariaDB inside it, runs the REAL scripts against it with default values and checks health,
# the secrets, a rotation and the migration of an old install (legacy .env + tt_* secrets from the former create-secrets.sh).
# Needs: docker, curl, python3, network (pulls the published backend image once). Not part of CI (heavy).
# Usage: scripts/test-swarm-setup.sh [IMAGE] [--keep]     default image: ghcr.io/magicalwig34653/timetrack-backend:latest
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
IMAGE="ghcr.io/magicalwig34653/timetrack-backend:latest"; KEEP=0
for a in "$@"; do case "$a" in --keep) KEEP=1 ;; *) IMAGE="$a" ;; esac; done
ROOT="$(mktemp -d)"; RUN="ttsetup$$"; DIND="$RUN-dind"; PORT_API=""; FAILS=0; N=0
cleanup() { [ "$KEEP" = 1 ] && { echo "kept: container $DIND, files $ROOT"; return; }; DOCKER_HOST="" docker rm -f "$DIND" >/dev/null 2>&1; rm -rf "$ROOT"; }
trap cleanup EXIT
ok() { N=$((N + 1)); if [ "$2" = 0 ]; then echo "ok $N - $1"; else echo "NOT OK $N - $1"; FAILS=$((FAILS + 1)); fi; }
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }

start_swarm() { # publishes the Docker API on a random loopback port and the stack port 18080 (the default) on the host
  unset DOCKER_HOST; docker rm -f "$DIND" >/dev/null 2>&1 # a second scenario starts from a fresh Swarm
  PORT_API="$(free_port)"
  docker run -d --privileged --name "$DIND" -e DOCKER_TLS_CERTDIR= -p "127.0.0.1:${PORT_API}:2375" -p 127.0.0.1:18080:18080 docker:29-dind >/dev/null || return 1
  for _ in $(seq 1 60); do DOCKER_HOST="tcp://127.0.0.1:${PORT_API}" docker info >/dev/null 2>&1 && break; sleep 1; done
  export DOCKER_HOST="tcp://127.0.0.1:${PORT_API}"
  docker swarm init >/dev/null 2>&1 || return 1
  for img in "$IMAGE" mariadb:12.3; do
    if ! DOCKER_HOST='' docker image inspect "$img" >/dev/null 2>&1; then DOCKER_HOST='' docker pull -q "$img" >/dev/null || return 1; fi
    DOCKER_HOST='' docker save "$img" | docker load >/dev/null || return 1
  done
  # The database runs next to the Swarm tasks; they reach it through the address of the dind container.
  DBIP="$(DOCKER_HOST='' docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$DIND")"
  docker run -d --name db -p 3306:3306 -e MARIADB_ROOT_PASSWORD=rootpw -e MARIADB_DATABASE=timetrack \
    -e MARIADB_USER=timetrack -e MARIADB_PASSWORD="$DBPW" mariadb:12.3 >/dev/null || return 1
  for _ in $(seq 1 90); do docker exec db mariadb -utimetrack -p"$DBPW" -e 'select 1' timetrack >/dev/null 2>&1 && return 0; sleep 1; done
  return 1
}
http() { curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$@"; }
wait_ready() { for _ in $(seq 1 60); do [ "$(http http://127.0.0.1:18080/ready)" = 200 ] && return 0; sleep 2; done; return 1; }

DBPW="Wegwerf-DB-Passwort-$$"
echo "# scenario 1: fresh install with default values"
start_swarm; ok "docker-in-docker Swarm and MariaDB are up" $?
W="$ROOT/swarm1"; mkdir -p "$W"; cp deploy/swarm/*.sh deploy/swarm/stack.yaml deploy/swarm/stack.env.example "$W/"
printf 'DB_HOST=%s\nDB_TLS=off\nDB_PASSWORD=%s\nPUBLIC_DOMAIN=timetrack.example.test\nTRUSTED_PROXY_CIDRS=10.0.0.0/8\nTIMETRACK_IMAGE=%s\n' "$DBIP" "$DBPW" "$IMAGE" > "$ROOT/answers1"
(cd "$W" && SETUP_HEALTH_WAIT=120 ./setup.sh --non-interactive --yes --answers-file "$ROOT/answers1") >"$ROOT/setup1.out" 2>&1; rc=$?
ok "setup.sh --non-interactive finished ($rc)" "$rc"; [ "$rc" = 0 ] || tail -25 "$ROOT/setup1.out"
wait_ready; ok "GET /ready answers 200 through the published port" $?
docker secret ls --format '{{.Name}}' | sort | tr '\n' ' ' | grep -q 'tt_apns_private_key tt_db_password tt_oidc_client_secret tt_smtp_password tt_storage_secret_key tt_vapid_private_key'; ok "six secrets exist under the default names" $?
docker service inspect timetrack_backend timetrack_migrate >/dev/null 2>&1; ok "services timetrack_backend and timetrack_migrate exist" $?
code="$(http -H 'Accept: text/html' http://127.0.0.1:18080/)"; ok "start address: GET / for a browser (Accept: text/html) answers 200 (got $code)" "$([ "$code" = 200 ] && echo 0 || echo 1)"; echo "  info: GET / without Accept: text/html -> $(http http://127.0.0.1:18080/) (API clients unchanged)"
ls -l "$W/stack.env" | cut -c1-10 | grep -q '^-rw-------$'; ok "stack.env has mode 600" $?
grep -q "$DBPW" "$W/stack.env" && r=1 || r=0; ok "no secret value in stack.env" $r
OUT="$(cd "$W" && ./settings.sh show 2>&1)"; echo "$OUT" | grep -q 'vorhanden' && ! echo "$OUT" | grep -q "$DBPW"; ok "settings.sh show lists the secrets without values" $?

echo "# rotation in the real Swarm"
printf 'Neues-SMTP-Passwort' > "$ROOT/smtp.pw"
(cd "$W" && ./settings.sh secret-rotate smtp --value-file "$ROOT/smtp.pw") >"$ROOT/rot1.out" 2>&1; rc=$?
ok "rotate smtp ($rc)" "$rc"; [ "$rc" = 0 ] || tail -15 "$ROOT/rot1.out"
n="$(sed -n 's/^SECRET_SMTP_PASSWORD_NAME=//p' "$W/stack.env")"
docker service inspect timetrack_backend --format '{{range .Spec.TaskTemplate.ContainerSpec.Secrets}}{{.SecretName}} {{end}}' | grep -q "$n"; ok "the backend service now uses $n" $?
docker secret inspect tt_smtp_password >/dev/null 2>&1 && r=1 || r=0; ok "the old placeholder secret was removed" $r
wait_ready; ok "backend stays ready after the rotation" $?
docker exec db mariadb -uroot -prootpw -e "ALTER USER 'timetrack'@'%' IDENTIFIED BY 'Rotiertes-DB-Passwort';" >/dev/null 2>&1
printf 'Rotiertes-DB-Passwort' > "$ROOT/db.pw"
(cd "$W" && ./settings.sh secret-rotate db --value-file "$ROOT/db.pw" --yes) >"$ROOT/rot2.out" 2>&1; rc=$?
ok "rotate db ($rc)" "$rc"; [ "$rc" = 0 ] || tail -15 "$ROOT/rot2.out"
wait_ready; ok "backend is ready with the rotated database password" $?
(cd "$W" && ./settings.sh secret-rotate vapid --yes) >"$ROOT/rot3.out" 2>&1; rc=$?; ok "rotate vapid ($rc)" "$rc"
wait_ready; ok "backend is ready with the new VAPID key" $?
(cd "$W" && ./settings.sh set SESSION_TTL_HOURS=200 && ./settings.sh apply) >"$ROOT/set1.out" 2>&1; rc=$?; ok "settings set + apply ($rc)" "$rc"
docker service inspect timetrack_backend --format '{{json .Spec.TaskTemplate.ContainerSpec.Env}}' | grep -q 'SESSION_TTL_HOURS=200'; ok "the changed setting reached the service" $?
(cd "$W" && ./setup.sh --non-interactive --yes) >"$ROOT/setup1b.out" 2>&1; rc=$?; ok "setup.sh again on the running stack is idempotent ($rc)" "$rc"
[ "$(docker secret ls -q | wc -l | tr -d ' ')" = 6 ]; ok "still exactly six secrets after the re-run" $?
docker rm -f "$DIND" >/dev/null 2>&1; unset DOCKER_HOST

echo "# scenario 2: migration of an old install (legacy .env, tt_* secrets from create-secrets.sh)"
start_swarm; ok "second Swarm is up" $?
W="$ROOT/swarm2"; mkdir -p "$W"
git show origin/main:deploy/swarm/create-secrets.sh > "$W/create-secrets.sh" && chmod +x "$W/create-secrets.sh"
printf '%s' "$DBPW" > "$ROOT/olddb.pw"
(cd "$W" && ./create-secrets.sh --db-password-file "$ROOT/olddb.pw") >"$ROOT/old.out" 2>&1; ok "old create-secrets.sh created the old secrets" $?
old_storage_id="$(docker secret inspect tt_storage_secret_key --format '{{.ID}}' 2>/dev/null)"
cp deploy/swarm/*.sh deploy/swarm/stack.yaml deploy/swarm/stack.env.example "$W/"
printf 'TIMETRACK_IMAGE=%s\nDB_HOST=%s\nDB_TLS=off\nPUBLIC_BASE_URL=https://timetrack.example.test\nWEBAUTHN_RP_ID=timetrack.example.test\nWEBAUTHN_ORIGIN=https://timetrack.example.test\nTRUSTED_PROXY_CIDRS=10.0.0.0/8\n' "$IMAGE" "$DBIP" > "$W/.env"
(cd "$W" && SETUP_HEALTH_WAIT=120 ./setup.sh --non-interactive --yes) >"$ROOT/setup2.out" 2>&1; rc=$?
ok "setup.sh migrates the old install ($rc)" "$rc"; [ "$rc" = 0 ] || tail -25 "$ROOT/setup2.out"
wait_ready; ok "backend ready with the ADOPTED old secrets" $?
[ "$(docker secret inspect tt_storage_secret_key --format '{{.ID}}')" = "$old_storage_id" ]; ok "old secrets were not re-created (same secret ID)" $?
[ -f "$W/stack.env" ] && [ -f "$W/.env.legacy" ] && [ ! -f "$W/.env" ]; ok "stack.env written, .env kept as .env.legacy" $?
(cd "$W" && ./update.sh --status --no-self-check) >"$ROOT/status2.out" 2>&1; rc=$?
# The public URL of the example domain is not reachable from here, so only the two public-URL problems may remain (exit 1).
grep -q '^Env-Datei: *\./stack\.env' "$ROOT/status2.out" && grep -q 'Keine Konfigurationsdrift' "$ROOT/status2.out" && grep -q 'Ergebnis: 2 Problem' "$ROOT/status2.out"
ok "update.sh --status reads stack.env, no drift (only the unreachable public URL is reported, rc=$rc)" $?

echo; echo "$((N - FAILS))/$N passed"; [ "$FAILS" = 0 ]
