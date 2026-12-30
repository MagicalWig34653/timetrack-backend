#!/usr/bin/env bash
# shellcheck disable=SC2319  # "cmd; ok name $?" is the assertion idiom of this file
# Throw-away Swarm acceptance for deploy/swarm/setup.sh and settings.sh: starts a docker-in-docker Swarm (its own daemon, the
# host Docker is not touched), a MariaDB WITHOUT TLS inside it and runs the REAL scripts from a REAL deploy-branch clone
# (built by scripts/sync-deploy-branch.sh from the committed HEAD) against it.
#   scenario 1: interactive run on a pseudo terminal with UNCHANGED default answers (only database host, database password,
#               domain and proxy network are typed), first with a deliberately WRONG database password (must fail, must not
#               start the backend), then the repeat with the right one; secrets, rotation, settings, idempotent re-run.
#   scenario 2: migration of an old install step by step as docs/DEPLOYMENT.md describes it (old flat directory with the former
#               create-secrets.sh, a running old stack, .env copied into the clone, setup.sh, deploy with the new file).
#   scenario 3: update of a running installation whose stack has no own network yet (released image, default answers) with
#               update.sh: refused without --apply-stack-drift, switch to the `internal` overlay, a proxy service inside the
#               Swarm, measured interruption, settings.sh change and update.sh --rollback.
# Needs: docker, git, curl, python3, network (pulls published backend images). CI: .github/workflows/swarm.yml.
# Usage: scripts/test-swarm-setup.sh [IMAGE] [--keep]     default image: ghcr.io/magicalwig34653/timetrack-backend:latest
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
REPO="$PWD"
DEFAULT_IMAGE="ghcr.io/magicalwig34653/timetrack-backend:latest"
IMAGE="$DEFAULT_IMAGE"; KEEP=0
for a in "$@"; do case "$a" in --keep) KEEP=1 ;; *) IMAGE="$a" ;; esac; done
ROOT="$(mktemp -d)"; RUN="ttsetup$$"; DIND="$RUN-dind"; PORT_API=""; FAILS=0; N=0
cleanup() { [ "$KEEP" = 1 ] && { echo "kept: container $DIND, files $ROOT"; return; }; DOCKER_HOST="" docker rm -fv "$DIND" >/dev/null 2>&1; rm -rf "$ROOT"; }
trap cleanup EXIT
ok() { N=$((N + 1)); if [ "$2" = 0 ]; then echo "ok $N - $1"; else echo "NOT OK $N - $1"; FAILS=$((FAILS + 1)); fi; }
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }

start_swarm() { # publishes the Docker API on a random loopback port and the stack port 18080 (the default) on the host
  unset DOCKER_HOST; docker rm -fv "$DIND" >/dev/null 2>&1 # a second scenario starts from a fresh Swarm
  PORT_API="$(free_port)"
  docker run -d --privileged --name "$DIND" -e DOCKER_TLS_CERTDIR= -p "127.0.0.1:${PORT_API}:2375" -p 127.0.0.1:18080:18080 docker:29-dind >/dev/null || return 1
  for _ in $(seq 1 60); do DOCKER_HOST="tcp://127.0.0.1:${PORT_API}" docker info >/dev/null 2>&1 && break; sleep 1; done
  export DOCKER_HOST="tcp://127.0.0.1:${PORT_API}"
  docker swarm init >/dev/null 2>&1 || return 1
  for img in "$IMAGE" mariadb:12.3; do
    if ! DOCKER_HOST='' docker image inspect "$img" >/dev/null 2>&1; then DOCKER_HOST='' docker pull -q "$img" >/dev/null || return 1; fi
    DOCKER_HOST='' docker save "$img" | docker load >/dev/null || return 1
  done
  # The database runs next to the Swarm tasks (no TLS, like a plain MariaDB); they reach it through the address of the dind container.
  DBIP="$(DOCKER_HOST='' docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$DIND")"
  docker run -d --name db -p 3306:3306 -e MARIADB_ROOT_PASSWORD=rootpw -e MARIADB_DATABASE=timetrack \
    -e MARIADB_USER=timetrack -e MARIADB_PASSWORD="$DBPW" mariadb:12.3 >/dev/null || return 1
  for _ in $(seq 1 90); do docker exec db mariadb -utimetrack -p"$DBPW" -e 'select 1' timetrack >/dev/null 2>&1 && return 0; sleep 1; done
  return 1
}
http() { curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$@"; }
wait_ready() { for _ in $(seq 1 60); do [ "$(http http://127.0.0.1:18080/ready)" = 200 ] && return 0; sleep 2; done; return 1; }

settle() { # waits until the migration task has ended and no rolling update of the backend runs
  for _ in $(seq 1 90); do
    case "$(docker service ps timetrack_migrate --format '{{.CurrentState}}' 2>/dev/null | head -n 1)" in Complete*|Failed*|Rejected*|Shutdown*)
      [ "$(docker service inspect timetrack_backend --format '{{if .UpdateStatus}}{{.UpdateStatus.State}}{{end}}' 2>/dev/null)" != updating ] && return 0 ;;
    esac
    sleep 2
  done
  return 1
}

# A run that ends while the migration task is still starting keeps its deploy lock (lock_finish). As an operator would:
# wait for the task, then release the orphaned lock, before the next deploy command.
release_left_lock() {
  settle
  if docker config rm timetrack_deployment-lock >/dev/null 2>&1; then echo "  info: released the deploy lock the previous run left behind"; fi
}

attached() { # service: the names of the networks the service is attached to, space separated
  local id
  for id in $(docker service inspect "$1" --format '{{range .Spec.TaskTemplate.Networks}}{{.Target}} {{end}}' 2>/dev/null); do
    docker network inspect "$id" --format '{{.Name}}' 2>/dev/null
  done | sort | tr '\n' ' ' | sed 's/ $//'
}
internal_network_ok() {
  [ "$(docker network inspect timetrack_internal --format '{{.Driver}} {{.Attachable}}' 2>/dev/null)" = "overlay true" ]
}
ingress_subnet() { docker network inspect ingress --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}'; }

# A real deploy branch, built from the committed HEAD by the real sync script in a throw-away clone (nothing is pushed).
make_deploy_clone() { # target dir
  [ -z "$(git status --porcelain)" ] || echo "  note: uncommitted changes are NOT part of this test (the clone is built from the committed HEAD)"
  rm -rf "$ROOT/srcclone"
  git clone -q --no-hardlinks "$REPO" "$ROOT/srcclone" || return 1
  ( cd "$ROOT/srcclone" && git checkout -q -B main HEAD && GIT_AUTHOR_NAME=swarm-test GIT_AUTHOR_EMAIL=swarm-test@example.test \
      GIT_COMMITTER_NAME=swarm-test GIT_COMMITTER_EMAIL=swarm-test@example.test scripts/sync-deploy-branch.sh >/dev/null ) || return 1
  git clone -q --branch deploy --single-branch "file://$ROOT/srcclone" "$1" || return 1
}

# Drives a script on a real pseudo terminal: every prompt gets Enter (= the default) unless PTY_ANSWERS ("regex<TAB>answer" lines)
# names an answer for it; confirmations "[J/n]" get j, "[j/N]" get n.
cat > "$ROOT/ptydrive.py" <<'PY'
import os, pty, re, select, sys, time
cwd, script = sys.argv[1:3]; args = sys.argv[3:]
answers = [tuple(l.split("\t", 1)) for l in os.environ.get("PTY_ANSWERS", "").splitlines() if "\t" in l]
pid, fd = pty.fork()
if pid == 0:
    os.chdir(cwd); os.execv(script, [script] + args)
buf = b""; out = b""; deadline = time.time() + 900; last = 0
while time.time() < deadline:
    r, _, _ = select.select([fd], [], [], 0.3)
    if r:
        try: d = os.read(fd, 4096)
        except OSError: break
        if not d: break
        buf += d; out += d
    text = buf.decode("utf-8", "replace")
    tail = text[last:]
    if tail.rstrip().endswith((":", "]", "?")) or re.search(r"\[[^\]]*\]:? ?$", tail):
        ans = "\n"; line = tail.splitlines()[-1] if tail.splitlines() else tail
        for rx, a in answers:
            if re.search(rx, line): ans = a + "\n"; break
        if re.search(r"\[J/n\]", tail) and ans == "\n": ans = "j\n"
        if re.search(r"\[j/N\]", tail) and ans == "\n": ans = "n\n"
        time.sleep(0.3)  # read -s switches the echo off right after the prompt
        os.write(fd, ans.encode()); last = len(text)
try: _, st = os.waitpid(pid, 0)
except ChildProcessError: st = 0
sys.stdout.write(out.decode("utf-8", "replace")); sys.exit(os.waitstatus_to_exitcode(st))
PY
pty() { PTY_ANSWERS="$1" python3 -I "$ROOT/ptydrive.py" "${@:2}"; } # answers cwd script args...

with_env() { # like the guide: export the .env of the clone, then run the command
  set -a
  # shellcheck disable=SC1090
  . "$ENVF"
  set +a
  "$@"
}

DBPW="Wegwerf-DB-Passwort-$$"
WRONGPW="Falsches-DB-Passwort-$$"
export SETUP_HEALTH_WAIT=120 SETUP_MIGRATE_WAIT=150 SETUP_BACKEND_WAIT=240

echo "# scenario 1: fresh install, interactive, UNCHANGED default answers"
start_swarm; ok "docker-in-docker Swarm and MariaDB (without TLS) are up" $?
make_deploy_clone "$ROOT/timetrack-deploy"; ok "deploy branch cloned (built by scripts/sync-deploy-branch.sh)" $?
CL="$ROOT/timetrack-deploy"; W="$CL/deploy/swarm"; ENVF="$CL/.env"
[ -f "$CL/.env.example" ] && [ -f "$CL/.gitignore" ] && grep -q '^\.env$' "$CL/.gitignore"; ok "the branch has .env.example and a .gitignore that ignores .env in its root" $?
typed="$(printf 'Datenbank-Host\t%s\nTrusted-Proxy-Netze\t10.0.0.0/8\nÖffentliche Domain\ttimetrack.example.test\n' "$DBIP")"
[ "$IMAGE" = "$DEFAULT_IMAGE" ] || typed="$typed$(printf '\nImage\t%s' "$IMAGE")"
# 1a. the database password is deliberately wrong: the run must fail and must not leave a half-working stack behind
wrong="$typed$(printf '\nDatenbank-Passwort \\(Eingabe\t%s\nDatenbank-Passwort \\(Wiederholung\t%s' "$WRONGPW" "$WRONGPW")"
pty "$wrong" "$W" ./setup.sh >"$ROOT/setup1a.out" 2>&1; rc=$?
[ "$rc" != 0 ]; ok "wrong database password: setup.sh fails with a non-zero exit code ($rc)" $?
grep -q 'Fertig' "$ROOT/setup1a.out" && r=1 || r=0; ok "wrong database password: no success message" $r
grep -q 'Die Datenbank lehnt Benutzer oder Passwort ab' "$ROOT/setup1a.out"; ok "wrong database password: the output shows the cause message (database refuses user or password)" $?
[ "$(docker service inspect timetrack_backend --format '{{.Spec.Mode.Replicated.Replicas}}' 2>/dev/null)" = 0 ]; ok "wrong database password: the backend was not started (0 replicas)" $?
grep -q "$WRONGPW" "$ROOT/setup1a.out" && r=1 || r=0; ok "wrong database password: not printed" $r
grep -q '^DB_TLS=off' "$ENVF"; ok "the default answer for the database TLS is 'off' (written to .env)" $?
# 1b. the repeat with the right password: same defaults, only the password differs
right="$typed$(printf '\nDatenbank-Passwort \\(Eingabe\t%s\nDatenbank-Passwort \\(Wiederholung\t%s' "$DBPW" "$DBPW")"
pty "$right" "$W" ./setup.sh >"$ROOT/setup1b.out" 2>&1; rc=$?
ok "repeat with the right password succeeds ($rc)" "$rc"; [ "$rc" = 0 ] || tail -30 "$ROOT/setup1b.out"
grep -q 'Fertig' "$ROOT/setup1b.out"; ok "repeat: success message" $?
wait_ready; ok "GET /ready answers 200 through the published port" $?
[ "$(docker service inspect timetrack_backend --format '{{.Spec.Mode.Replicated.Replicas}}')" = 1 ]; ok "the backend runs with 1 replica (the 0 of the failed run was not carried over)" $?
grep -q '^SECRET_DB_PASSWORD_NAME=tt_db_password_[0-9]\{14\}$' "$ENVF"; ok "the wrong database secret was replaced by a new one (tt_db_password_<time>)" $?
docker secret inspect tt_db_password >/dev/null 2>&1 && r=1 || r=0; ok "the old wrong database secret was removed" $r
[ "$(docker secret ls -q | wc -l | tr -d ' ')" = 6 ]; ok "exactly six secrets exist" $?
docker service inspect timetrack_backend timetrack_migrate >/dev/null 2>&1; ok "services timetrack_backend and timetrack_migrate exist" $?
internal_network_ok; ok "the stack network timetrack_internal is an attachable overlay" $?
for svc in timetrack_backend timetrack_migrate; do
  got="$(attached "$svc")"; case " $got " in *" timetrack_internal "*) r=0 ;; *) r=1 ;; esac
  ok "$svc is attached to timetrack_internal (got: $got)" $r
done
code="$(http -H 'Accept: text/html' http://127.0.0.1:18080/)"; ok "start address: GET / for a browser (Accept: text/html) answers 200 (got $code)" "$([ "$code" = 200 ] && echo 0 || echo 1)"; echo "  info: GET / without Accept: text/html -> $(http http://127.0.0.1:18080/) (API clients unchanged)"
ls -l "$ENVF" | cut -c1-10 | grep -q '^-rw-------$'; ok ".env has mode 600" $?
grep -q "$DBPW" "$ENVF" && r=1 || r=0; ok "no secret value in .env" $r
[ -z "$(cd "$CL" && git status --porcelain)" ]; ok "the clone stays clean: .env and the backups are ignored by git" $?
OUT="$(cd "$W" && ./settings.sh show 2>&1)"; echo "$OUT" | grep -q 'vorhanden' && ! echo "$OUT" | grep -q "$DBPW"; ok "settings.sh show lists the secrets without values" $?

echo "# rotation in the real Swarm"
printf 'Neues-SMTP-Passwort' > "$ROOT/smtp.pw"
(cd "$W" && ./settings.sh secret-rotate smtp --value-file "$ROOT/smtp.pw") >"$ROOT/rot1.out" 2>&1; rc=$?
ok "rotate smtp ($rc)" "$rc"; [ "$rc" = 0 ] || tail -15 "$ROOT/rot1.out"
n="$(sed -n 's/^SECRET_SMTP_PASSWORD_NAME=//p' "$ENVF")"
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
# N1/N4: a rotation with a WRONG database password. The backend cannot log in, Swarm rolls the update back. Afterwards the stack must
# count as running for setup.sh (dry run and real run ask nothing), the new secret must be gone and the wait must stay short.
BEFORE_DB="$(sed -n 's/^SECRET_DB_PASSWORD_NAME=//p' "$ENVF")"
printf 'Falsch-Rotiert-%s' "$$" > "$ROOT/dbbad.pw"
t0=$SECONDS
(cd "$W" && ./settings.sh secret-rotate db --value-file "$ROOT/dbbad.pw" --yes) >"$ROOT/rot5.out" 2>&1; rc=$?; dur=$((SECONDS - t0))
echo "  info: rotation with a wrong database password took ${dur} s (exit code $rc)"; tail -12 "$ROOT/rot5.out" | sed 's/^/  | /'
[ "$rc" != 0 ]; ok "wrong database password in a rotation: the run fails ($rc)" $?
[ "$dur" -lt 420 ]; ok "wrong database password in a rotation: finished within 7 minutes (${dur} s, was about 8 minutes)" $?
grep -q 'ist entfernt' "$ROOT/rot5.out" && ! grep -q 'ein Dienst nutzt es noch' "$ROOT/rot5.out"; ok "wrong database password in a rotation: the message says the new secret is removed" $?
[ "$(sed -n 's/^SECRET_DB_PASSWORD_NAME=//p' "$ENVF")" = "$BEFORE_DB" ]; ok "wrong database password in a rotation: .env names the old secret again" $?
[ "$(docker secret ls -q | wc -l | tr -d ' ')" = 6 ]; ok "wrong database password in a rotation: exactly six secrets remain (the new one is gone)" $?
wait_ready; ok "wrong database password in a rotation: the old backend is still ready" $?
release_left_lock
pty "" "$W" ./setup.sh --dry-run >"$ROOT/after_bad_dry.out" 2>&1; rc=$?
[ "$rc" = 0 ] && ! grep -q 'läuft nicht' "$ROOT/after_bad_dry.out" && ! grep -q 'Datenbank-Passwort (Eingabe' "$ROOT/after_bad_dry.out" && [ "$(grep -c 'vorhanden, unverändert' "$ROOT/after_bad_dry.out")" = 6 ]; ok "after the failed rotation: setup.sh --dry-run on the running stack asks for no password ($rc)" $?
[ "$rc" = 0 ] || tail -20 "$ROOT/after_bad_dry.out"
pty "" "$W" ./setup.sh >"$ROOT/after_bad_run.out" 2>&1; rc=$?
[ "$rc" = 0 ] && ! grep -q 'läuft nicht' "$ROOT/after_bad_run.out" && ! grep -q 'Datenbank-Passwort (Eingabe' "$ROOT/after_bad_run.out"; ok "after the failed rotation: setup.sh on the running stack asks for no password ($rc)" $?
[ "$rc" = 0 ] || tail -20 "$ROOT/after_bad_run.out"
[ "$(docker secret ls -q | wc -l | tr -d ' ')" = 6 ]; ok "after the failed rotation: still exactly six secrets" $?
wait_ready; ok "after the failed rotation: the backend is ready" $?
# a rotation whose rollout fails: the old state is deployed again and the message tells the truth about the new secret
printf 'x' > "$ROOT/bad.key"
(cd "$W" && ./settings.sh secret-rotate apns --value-file "$ROOT/bad.key") >"$ROOT/rot4.out" 2>&1; rc=$?
[ "$rc" != 0 ] && grep -q 'PEM\|ungültig\|Schlüssel' "$ROOT/rot4.out"; ok "an invalid APNs key is refused before anything is changed ($rc)" $?
release_left_lock
(cd "$W" && ./settings.sh set SESSION_TTL_HOURS=200 && ./settings.sh apply) >"$ROOT/set1.out" 2>&1; rc=$?; ok "settings set + apply ($rc)" "$rc"; [ "$rc" = 0 ] || tail -30 "$ROOT/set1.out"
docker service inspect timetrack_backend --format '{{json .Spec.TaskTemplate.ContainerSpec.Env}}' | grep -q 'SESSION_TTL_HOURS=200'; ok "the changed setting reached the service" $?
got="$(attached timetrack_backend)"; case " $got " in *" timetrack_internal "*) r=0 ;; *) r=1 ;; esac; ok "after settings apply the backend stays on timetrack_internal (got: $got)" $r
release_left_lock
(cd "$W" && ./setup.sh --non-interactive --yes) >"$ROOT/setup1c.out" 2>&1; rc=$?; ok "setup.sh again on the running stack is idempotent ($rc)" "$rc"; [ "$rc" = 0 ] || tail -30 "$ROOT/setup1c.out"
[ "$(docker secret ls -q | wc -l | tr -d ' ')" = 6 ]; ok "still exactly six secrets after the re-run" $?
(cd "$W" && ./setup.sh --dry-run --non-interactive --yes) >"$ROOT/dry1.out" 2>&1; rc=$?
[ "$rc" = 0 ] && ! grep -q 'wird angelegt' "$ROOT/dry1.out" && ! grep -q 'Datenbank-Passwort fehlt' "$ROOT/dry1.out"; ok "dry run on the existing stack shows the real plan, asks for nothing ($rc)" $?
docker rm -fv "$DIND" >/dev/null 2>&1; unset DOCKER_HOST

echo "# scenario 2: migration of an old install, step by step as docs/DEPLOYMENT.md describes it"
start_swarm; ok "second Swarm is up" $?
del="$(git log --diff-filter=D --format=%H -n 1 -- deploy/swarm/create-secrets.sh)"
[ -n "$del" ] && git show "$del^:deploy/swarm/create-secrets.sh" > "$ROOT/create-secrets.sh" && git show "$del^:deploy/swarm/stack.yaml" > "$ROOT/old-stack.yml"; ok "the former create-secrets.sh and stack file are taken from the commit before their removal (${del:0:7})" $?
OLD="$ROOT/timetrack"; mkdir -p "$OLD"; mv "$ROOT/create-secrets.sh" "$OLD/"; mv "$ROOT/old-stack.yml" "$OLD/timetrack-stack.yml"; chmod +x "$OLD/create-secrets.sh"
printf '%s' "$DBPW" > "$ROOT/olddb.pw"
(cd "$OLD" && ./create-secrets.sh --db-password-file "$ROOT/olddb.pw") >"$ROOT/old.out" 2>&1; ok "old create-secrets.sh created the old secrets" $?
printf 'TIMETRACK_IMAGE=%s\nDB_HOST=%s\nDB_TLS=off\nPUBLIC_BASE_URL=https://timetrack.example.test\nWEBAUTHN_RP_ID=timetrack.example.test\nWEBAUTHN_ORIGIN=https://timetrack.example.test\nTRUSTED_PROXY_CIDRS=10.0.0.0/8\n' "$IMAGE" "$DBIP" > "$OLD/.env"; chmod 600 "$OLD/.env"; cp -p "$OLD/.env" "$OLD/.env.bak"
# the old stack as it ran before: deploy with 0 replicas, wait for the migration, then the backend
( cd "$OLD" && set -a && . ./.env && set +a && BACKEND_REPLICAS=0 docker stack deploy --with-registry-auth --resolve-image never -c timetrack-stack.yml timetrack ) >"$ROOT/oldstack.out" 2>&1; ok "the old stack is deployed (0 replicas)" $?
for _ in $(seq 1 60); do docker service ps timetrack_migrate --format '{{.CurrentState}}' 2>/dev/null | head -n 1 | grep -q '^Complete' && break; sleep 2; done
docker service update --replicas 1 timetrack_backend >/dev/null 2>&1; wait_ready; ok "the old stack runs and is ready" $?
old_storage_id="$(docker secret inspect tt_storage_secret_key --format '{{.ID}}' 2>/dev/null)"
old_image="$(docker service inspect timetrack_backend --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}' | sed 's/@sha256:.*//')"
# step 1: back up the directory and note the actual state
BK="$ROOT/timetrack.backup"; cp -a "$OLD" "$BK"; [ -f "$BK/.env" ] && [ -f "$BK/.env.bak" ]; ok "step 1: backup contains .env and .env.bak" $?
# step 2: the branch in a NEW neighbour directory
make_deploy_clone "$ROOT/timetrack-deploy2"; ok "step 2: deploy branch cloned next to the old directory" $?
W="$ROOT/timetrack-deploy2/deploy/swarm"; ENVF="$ROOT/timetrack-deploy2/.env"
(cd "$W" && ./update.sh --version) 2>&1 | grep -q 'update.sh Version 2\.'; ok "step 2: update.sh --version reports 2.x" $?
# step 3: the old .env goes to the ROOT of the clone, setup.sh completes it in place
cp -p "$OLD/.env" "$ENVF"; cp -p "$OLD/.env.bak" "$ROOT/timetrack-deploy2/" ; chmod 600 "$ENVF"
pty "" "$W" ./setup.sh --dry-run >"$ROOT/mig_dry.out" 2>&1; rc=$?
[ "$rc" = 0 ] && ! grep -q 'wird angelegt' "$ROOT/mig_dry.out"; ok "step 3: setup.sh --dry-run asks nothing and plans to create nothing ($rc)" $?
cmp -s "$ENVF" "$OLD/.env"; ok "step 3: the dry run did not touch the copied .env" $?
pty "" "$W" ./setup.sh --no-deploy >"$ROOT/mig_nodeploy.out" 2>&1; rc=$?
ok "step 3: setup.sh --no-deploy completes the .env ($rc)" "$rc"; [ "$rc" = 0 ] || tail -25 "$ROOT/mig_nodeploy.out"
grep -q '^DB_TLS=off' "$ENVF" && grep -q '^SECRET_DB_PASSWORD_NAME=tt_db_password$' "$ENVF" && grep -q '^DB_HOST=' "$ENVF"; ok "step 3: .env keeps DB_HOST/DB_TLS and names the adopted secrets" $?
ls "$ROOT/timetrack-deploy2"/.env.bak.* >/dev/null 2>&1; ok "step 3: a copy of the old .env stays as .env.bak.<time>" $?
[ "$(docker secret inspect tt_storage_secret_key --format '{{.ID}}')" = "$old_storage_id" ]; ok "step 3: the old secrets were not re-created (same secret ID)" $?
[ "$(docker service inspect timetrack_backend --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}' | sed 's/@sha256:.*//')" = "$old_image" ]; ok "step 3: the running stack was not changed (--no-deploy)" $?
# step 4: compare old and new (read only)
(cd "$W" && ./migrate-dir.sh --old-stack "$OLD/timetrack-stack.yml" --old-env "$OLD/.env") >"$ROOT/mig_cmp.out" 2>&1; rc=$?
ok "step 4: migrate-dir.sh compares the old and the new files (rc=$rc)" "$([ "$rc" -le 1 ] && echo 0 || echo 1)"
# step 6: the rendered configuration
( cd "$W" && with_env docker stack config -c stack.yaml >"$ROOT/neu.yml" 2>"$ROOT/neu.err" ); ok "step 6: docker stack config renders the new file with the .env of the clone root" $?
# step 7: status of the new directory
(cd "$W" && ./update.sh --status --no-self-check) >"$ROOT/status2.out" 2>&1
grep -q "^Env-Datei: *$ENVF\|^Env-Datei: .*timetrack-deploy2/\.env" "$ROOT/status2.out" && ! grep -q 'Keine .env gefunden' "$ROOT/status2.out"; ok "step 7: update.sh --status finds the .env in the clone root" $?
# step 8: deploy with the new file (the guide exports the .env first); the image stays the one that runs
( cd "$W" && with_env docker stack deploy --with-registry-auth --resolve-image never -c stack.yaml timetrack ) >"$ROOT/mig_deploy.out" 2>&1; ok "step 8: docker stack deploy with the new stack.yaml" $?
wait_ready; ok "step 8: the backend is ready after the deploy with the new file" $?
settle # stack deploy returns before the rolling update has finished; --status would report it as running
[ "$(docker secret inspect tt_storage_secret_key --format '{{.ID}}')" = "$old_storage_id" ]; ok "step 8: the storage secret is still the old one" $?
(cd "$W" && ./update.sh --status --no-self-check) >"$ROOT/status3.out" 2>&1
# The public URL of the example domain is not reachable from here, so only the two public-URL problems may remain.
grep -q 'Keine Konfigurationsdrift' "$ROOT/status3.out" && grep -q 'Ergebnis: 2 Problem' "$ROOT/status3.out"; rc=$?; ok "step 8: update.sh --status reports no drift (only the unreachable public URL)" "$rc"; [ "$rc" = 0 ] || cat "$ROOT/status3.out"
(cd "$W" && ./setup.sh --non-interactive --yes) >"$ROOT/mig_again.out" 2>&1; rc=$?; ok "setup.sh again on the migrated stack is idempotent ($rc)" "$rc"

echo "# scenario 3: update of a running installation without an own stack network (update.sh, settings.sh, rollback)"
OLD_RELEASE="${DEFAULT_IMAGE%:*}:0.2.0"
start_swarm; ok "fresh Swarm for the update scenario" $?
make_deploy_clone "$ROOT/timetrack-deploy3"; ok "deploy branch cloned for the update scenario" $?
CL="$ROOT/timetrack-deploy3"; W="$CL/deploy/swarm"; ENVF="$CL/.env"
# the stack file as it was before the own network: no service `networks:` and no top-level `networks:` block
python3 -I - "$W/stack.yaml" <<'PY'
import re, sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
text = re.sub(r"(?m)^    networks: \[internal\]\n", "", text)
text = re.sub(r"(?m)^networks:\n(?:  .*\n)+\n?", "", text)
open(path, "w", encoding="utf-8").write(text)
PY
typed="$(printf 'Datenbank-Host\t%s\nTrusted-Proxy-Netze\t10.0.0.0/8\nÖffentliche Domain\ttimetrack.example.test\nImage\t%s' "$DBIP" "$OLD_RELEASE")"
typed="$typed$(printf '\nDatenbank-Passwort \\(Eingabe\t%s\nDatenbank-Passwort \\(Wiederholung\t%s' "$DBPW" "$DBPW")"
pty "$typed" "$W" ./setup.sh >"$ROOT/old_setup.out" 2>&1; rc=$?
ok "old state: setup.sh installs release ${OLD_RELEASE##*:} ($rc)" "$rc"; [ "$rc" = 0 ] || tail -30 "$ROOT/old_setup.out"
got="$(attached timetrack_backend)"; [ "$got" = timetrack_default ]; ok "old state: the backend is on timetrack_default only (got: $got)" $?
ingress_before="$(ingress_subnet)"
# a reverse proxy running inside the Swarm: reaches the backend by service name over the stack network. It only sleeps, so the
# image's HEALTHCHECK has to be off or the task never converges.
docker service create --detach=false --name proxy --network timetrack_default --no-healthcheck --no-resolve-image --entrypoint sleep "$OLD_RELEASE" 3600 >/dev/null 2>&1; ok "old state: a proxy service joins timetrack_default" $?
proxy_get() { docker exec "$(docker ps -qf label=com.docker.swarm.service.name=proxy | head -1)" curl -s -o /dev/null -w '%{http_code}' --max-time 2 http://timetrack_backend:8080/ready 2>/dev/null; }
[ "$(proxy_get)" = 200 ]; ok "old state: the proxy reaches the backend" $?

( cd "$W" && git checkout -q -- stack.yaml )
(cd "$W" && ./update.sh --tag "${IMAGE##*:}" --yes --no-self-check) >"$ROOT/upd_refused.out" 2>&1; rc=$?
[ "$rc" != 0 ] && grep -q 'Netzwerkzuordnungen' "$ROOT/upd_refused.out" && grep -q -- '--apply-stack-drift' "$ROOT/upd_refused.out"; ok "update.sh without --apply-stack-drift stops and names the network drift ($rc)" $?
got="$(attached timetrack_backend)"; [ "$got" = timetrack_default ]; ok "the refused update changed nothing (got: $got)" $?

: >"$ROOT/poll.log"
( while :; do echo "$(date +%s) published=$(http http://127.0.0.1:18080/ready)"; sleep 0.5; done ) >>"$ROOT/poll.log" 2>/dev/null &
poll=$!
(cd "$W" && ./update.sh --tag "${IMAGE##*:}" --apply-stack-drift --yes --no-self-check) >"$ROOT/upd.out" 2>&1; rc=$?
ok "update.sh --apply-stack-drift from ${OLD_RELEASE##*:} to ${IMAGE##*:} succeeds ($rc)" "$rc"; [ "$rc" = 0 ] || tail -30 "$ROOT/upd.out"
wait_ready; ok "the backend is ready after the update" $?
kill "$poll"; wait "$poll" 2>/dev/null
echo "  info: published port during the update: $(grep -c . "$ROOT/poll.log") probes, $(grep -vc 'published=200' "$ROOT/poll.log") without 200"
internal_network_ok; ok "update: timetrack_internal is an attachable overlay" $?
got="$(attached timetrack_backend)"; [ "$got" = timetrack_internal ]; ok "update: the backend is on timetrack_internal only (got: $got)" $?
got="$(attached timetrack_migrate)"; [ "$got" = timetrack_internal ]; ok "update: the migrate job is on timetrack_internal only (got: $got)" $?
[ "$(ingress_subnet)" = "$ingress_before" ]; ok "update: the ingress subnet (published port, TRUSTED_PROXY_CIDRS) is unchanged ($ingress_before)" $?
code="$(proxy_get)"; [ "$code" != 200 ]; ok "update: a proxy still on timetrack_default no longer reaches the backend (got $code)" $?
docker service update --detach=false --network-add timetrack_internal proxy >/dev/null 2>&1
code="$(proxy_get)"; [ "$code" = 200 ]; ok "update: after joining timetrack_internal the proxy reaches the backend (got $code)" $?
echo "  info: subnets now: default=$(docker network inspect timetrack_default --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}') internal=$(docker network inspect timetrack_internal --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}') ingress=$(ingress_subnet)"
(cd "$W" && ./update.sh --status --no-self-check) >"$ROOT/upd_status.out" 2>&1
grep -q 'Keine Konfigurationsdrift' "$ROOT/upd_status.out"; ok "update: update.sh --status reports no drift" $?
release_left_lock
(cd "$W" && ./settings.sh set SESSION_TTL_HOURS=200 && ./settings.sh apply) >"$ROOT/upd_set.out" 2>&1; rc=$?; ok "update: settings set + apply ($rc)" "$rc"
docker service inspect timetrack_backend --format '{{json .Spec.TaskTemplate.ContainerSpec.Env}}' | grep -q 'SESSION_TTL_HOURS=200' && [ "$(attached timetrack_backend)" = timetrack_internal ]; ok "update: the changed setting reached the service, network unchanged" $?
release_left_lock
(cd "$W" && ./update.sh --rollback --yes --no-self-check) >"$ROOT/rollback.out" 2>&1; rc=$?
ok "update.sh --rollback ($rc)" "$rc"; [ "$rc" = 0 ] || tail -30 "$ROOT/rollback.out"
docker service inspect timetrack_backend --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}' | grep -q ":${OLD_RELEASE##*:}\(@\|$\)"; ok "rollback: the backend runs ${OLD_RELEASE##*:} again" $?
wait_ready; ok "rollback: the old release is ready" $?
[ "$(attached timetrack_backend)" = timetrack_internal ] && [ "$(proxy_get)" = 200 ]; ok "rollback: stays on timetrack_internal, the proxy still reaches it" $?

echo; echo "$((N - FAILS))/$N passed"; [ "$FAILS" = 0 ]
