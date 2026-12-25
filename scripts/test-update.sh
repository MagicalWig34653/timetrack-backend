#!/usr/bin/env bash
# Offline tests for deploy/swarm/update.sh: runs the real script against stub `docker` (stateful fake Swarm) and uses
# file:// URLs for the self-update. No Swarm, no registry, no network. Usage: scripts/test-update.sh
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
SRC="$PWD/deploy/swarm"
PWD_ROOT="$PWD"; REAL_CURL="$(command -v curl)"; export REAL_CURL
ROOT="$(mktemp -d)"; export REGISTRY_DIR="$ROOT/registry"; trap 'rm -rf "$ROOT"' EXIT
FAILS=0; N=0

OLD_IMAGE="ghcr.io/example/timetrack-backend:sha-aaaaaaa"
NEW_TAG="sha-4b42364"
NEW_IMAGE="ghcr.io/example/timetrack-backend:${NEW_TAG}"

mkdir -p "$ROOT/bin"
cat > "$ROOT/bin/curl" <<'STUB'
#!/usr/bin/env bash
# Fake ghcr.io for the "Was ist neu" tests: serves $REGISTRY_DIR (token, m-<tag> manifests, b-<digest> config blobs);
# anything unknown fails like curl -f (no network in these tests). Other URLs (file://) go to the real curl.
url=""; for a in "$@"; do case "$a" in https://ghcr.io/*) url="$a" ;; esac; done
if [ -z "$url" ]; then exec "$REAL_CURL" "$@"; fi
case "$url" in
  https://ghcr.io/token*) echo '{"token":"t"}' ;;
  */manifests/*) f="$REGISTRY_DIR/m-${url##*/manifests/}"; [ -f "$f" ] && cat "$f" || exit 22 ;;
  */blobs/*) f="$REGISTRY_DIR/b-${url##*/blobs/}"; [ -f "$f" ] && cat "$f" || exit 22 ;;
  *) exit 22 ;;
esac
STUB
chmod +x "$ROOT/bin/curl"
cat > "$ROOT/bin/docker" <<'STUB'
#!/usr/bin/env bash
# Fake Swarm. State lives in $ST: migrate_exists (0/1), tasks (ids), mode (done|hang|fail), ustate.
echo "docker $*" >> "$ST/log"
args="$*"
exists() { [ "$(cat "$ST/migrate_exists")" = 1 ]; }
nosvc() { echo "Error response from daemon: No such service: $1" >&2; exit 1; }
[ "$1" = info ] && { [ -f "$ST/info_fail" ] && { echo "Cannot connect to the Docker daemon" >&2; exit 1; }; echo "active true"; exit 0; }
if [ "$1 $2" = "config create" ]; then
  name="${*: -2:1}"; mkdir -p "$ST/configs"
  [ -f "$ST/configs/$name" ] && { echo "Error response from daemon: config $name already exists" >&2; exit 1; }
  cat >/dev/null; tool=""; host=""; user=""; pid=""; tag=""; token=""
  for a in "$@"; do case "$a" in
    timetrack.lock.tool=*) tool="${a#*=}" ;; timetrack.lock.host=*) host="${a#*=}" ;; timetrack.lock.user=*) user="${a#*=}" ;;
    timetrack.lock.pid=*) pid="${a#*=}" ;; timetrack.lock.tag=*) tag="${a#*=}" ;; timetrack.lock.token=*) token="${a#*=}" ;; esac; done
  echo "cfg-$name|$(date +%s)|$tool|$host|$user|$pid|$tag|$token" > "$ST/configs/$name"; exit 0
fi
if [ "$1 $2" = "config inspect" ]; then f="$ST/configs/${*: -1}"; [ -f "$f" ] && { cat "$f"; exit 0; }; echo "no such config" >&2; exit 1; fi
if [ "$1 $2" = "config rm" ]; then rm -f "$ST/configs/${3#cfg-}"; exit 0; fi
if [ "$1" = inspect ]; then
  n=0; while IFS='|' read -r id node state err; do n=$((n + 1)); case " $* " in *" $id "*) echo "$n $(echo "${state%% *}" | tr '[:upper:]' '[:lower:]') $id" ;; esac; done < "$ST/tasks"
  exit 0
fi
if [ "$1 $2" = "stack config" ]; then
  [ -f "$ST/config_fail" ] && { echo 'sensitive-render-error' >&2; exit 1; }
  if [ -f "$ST/real_rendered" ]; then cat "$ST/real_rendered"; exit 0; fi
  # Only emulate the interpolation and overlay fields exercised below; the real CLI case checks YAML normalization.
  awk -v host="${SMTP_HOST:-smtp.example.org}" '
    /^      SMTP_HOST:/ {$0="      SMTP_HOST: " host} {print}
  ' "$ST/rendered" | sed "s/APNS_ENABLED: \"true\"/APNS_ENABLED: \"$([ -f override.yaml ] && echo false || echo true)\"/"
  exit 0
fi
if [ "$1 $2" = "secret ls" ]; then
  [ -f "$ST/missing_secret" ] || echo tt_oidc_client_secret
  exit 0
fi
if [ "$1 $2" = "network ls" ]; then echo 'network123 timetrack_default'; exit 0; fi
if [ "$1 $2" = "service inspect" ]; then
  name="${*: -1}"
  if [[ "$args" == *'{{json .Spec}}'* ]]; then
    if [ "$name" = timetrack_backend-pinned ]; then [ -f "$ST/pinned_exists" ] || nosvc "$name"; cat "$ST/pinned_spec"; exit 0; fi
    jq '.[0].Spec' "$ST/service"; exit 0
  fi
  if [ "$name" = timetrack_migrate ]; then exists || nosvc "$name"; echo abc123; exit 0; fi
  if [ "$name" = timetrack_backend-pinned ]; then
    [ -f "$ST/pinned_exists" ] || nosvc "$name"
    case "$args" in
      *ContainerSpec.Image*) cat "$ST/pinned_image" ;;
      *Replicated.Replicas*) cat "$ST/pinned_replicas" ;;
      *UpdateStatus.State*) echo completed ;;
      *) echo pinned123 ;;
    esac
    exit 0
  fi
  case "$args" in
    *ContainerSpec.Image*) cat "$ST/live_image" 2>/dev/null || echo "ghcr.io/example/timetrack-backend:sha-aaaaaaa@sha256:0123456789abcdef" ;;
    *Replicated.Replicas*) echo 2 ;;
    *UpdateStatus.State*) cat "$ST/ustate" 2>/dev/null || echo completed ;;
    *UpdateStatus.Message*) echo "update paused" ;;
    *) echo abc123 ;;
  esac
  exit 0
fi
if [ "$1 $2" = "service ps" ]; then
  name="$3"
  if [ "$name" = timetrack_migrate ]; then
    exists || nosvc "$name"
    case "$args" in
      *"--format {{.ID}}") cut -d'|' -f1 "$ST/tasks" ;;
      *"-q"*) cat "$ST/tasks" 2>/dev/null | cut -d'|' -f1 ;;
      *"{{.ID}}|"*) cat "$ST/tasks" 2>/dev/null | cut -d'|' -f1,2,3,4 ;;
      *"--format"*) cat "$ST/tasks" 2>/dev/null | tail -n 1 | cut -d'|' -f3,4 ;;
      *) cat "$ST/tasks" 2>/dev/null ;;
    esac
    exit 0
  fi
  case "$args" in *"{{.CurrentState}}"*) echo "Running 1 minute ago" ;; *) echo "timetrack_backend.1 node1 img Running" ;; esac
  exit 0
fi
if [ "$1 $2" = "service update" ]; then
  name="${*: -1}"
  if [ "$name" = timetrack_migrate ]; then
    exists || nosvc "$name"
    tid="t$(( $(wc -l < "$ST/tasks") + 1 ))"
    case "$(cat "$ST/mode")" in
      done) echo "$tid|node1|Complete 1 second ago|" >> "$ST/tasks" ;;
      hang) echo "$tid|node1|Running 3 seconds ago|" >> "$ST/tasks" ;;
      fail) echo "$tid|node1|Failed 1 second ago|task: non-zero exit (1)" >> "$ST/tasks" ;;
    esac
    exit 0
  fi
  if [ "$name" = timetrack_backend-pinned ]; then
    [ -f "$ST/pinned_exists" ] || nosvc "$name"
    img="$(printf '%s\n' "$@" | awk 'p {print; exit} $0=="--image" {p=1}')"; [ -z "$img" ] || echo "$img" > "$ST/pinned_image"
    exit 0
  fi
  [ -f "$ST/backend_update_fail" ] && { echo "Error: update failed" >&2; exit 1; }
  img="$(printf '%s\n' "$@" | awk 'p {print; exit} $0=="--image" {p=1}')"; [ -z "$img" ] || echo "$img" > "$ST/live_image"
  exit 0
fi
if [ "$1 $2" = "service ls" ]; then
  # Real `docker service ls --filter name=X` matches by PREFIX: with backend-pinned present both rows are returned.
  if [ -f "$ST/pinned_exists" ] && [[ "$args" != *"name=timetrack_backend-pinned"* ]]; then
    case "$args" in *"{{.Name}}"*) printf 'timetrack_backend 2/2\ntimetrack_backend-pinned %s\n' "$(cat "$ST/pinned_ls")" ;; *) printf '2/2\n%s\n' "$(cat "$ST/pinned_ls")" ;; esac
  elif [[ "$args" == *"name=timetrack_backend-pinned"* ]]; then
    case "$args" in *"{{.Name}}"*) echo "timetrack_backend-pinned $(cat "$ST/pinned_ls")" ;; *) cat "$ST/pinned_ls" ;; esac
  else case "$args" in *"{{.Name}}"*) echo "timetrack_backend 2/2" ;; *) echo "2/2" ;; esac; fi
  exit 0
fi
if [ "$1 $2" = "service logs" ]; then echo "No new migrations."; exit 0; fi
if [ "$1 $2" = "stack deploy" ]; then
  echo "STACKDEPLOY TIMETRACK_IMAGE=${TIMETRACK_IMAGE:-} BACKEND_REPLICAS=${BACKEND_REPLICAS:-}" >> "$ST/log"
  [ -f "$ST/stack_fail" ] && { echo "failed to create service timetrack_migrate" >&2; exit 1; }
  jq -e '.services.backend | (.image | endswith("@sha256:0123456789abcdef")) and (.deploy.replicas == 2)' "${@: -2:1}" >/dev/null
  [ "$?" = 0 ] || exit 1
  cp "$ST/reconciled" "$ST/service"
  echo 1 > "$ST/migrate_exists"; echo "t1|node1|Complete 2 seconds ago|" > "$ST/tasks"
  exit 0
fi
echo "unexpected docker call: $*" >&2; exit 99
STUB
chmod +x "$ROOT/bin/docker"

# new_case NAME [migrate_exists] [mode]: fresh sandbox with script, stack file, .env; sets D (dir) and ST (stub state).
new_case() {
  D="$ROOT/$1"; ST="$D/state"; mkdir -p "$D/app" "$ST" "$D/tmp"
  cp "$SRC/update.sh" "$D/app/update.sh"; cp "$SRC/stack.yaml" "$D/app/stack.yaml"
  printf 'TIMETRACK_IMAGE=%s\nPUBLIC_BASE_URL=file://%s/web\nOTHER=1\n' "$OLD_IMAGE" "$D" > "$D/app/.env"
  echo "${2:-1}" > "$ST/migrate_exists"; echo "${3:-done}" > "$ST/mode"
  if [ "${2:-1}" = 1 ]; then echo "t1|node1|Complete 1 hour ago|" > "$ST/tasks"; else : > "$ST/tasks"; fi
  cat > "$ST/rendered" <<'YAML'
services:
  backend:
    environment:
      SMTP_HOST: smtp.example.org
      APNS_ENABLED: "true"
      SMTP_PASSWORD: desired-sensitive-value
    secrets:
      - source: oidc
        target: tt_oidc_client_secret
    deploy:
      replicas: 2
secrets:
  oidc:
    external: true
    name: tt_oidc_client_secret
YAML
  cat > "$ST/service" <<'JSON'
[{"Spec":{"TaskTemplate":{"ContainerSpec":{"Env":["SMTP_HOST=smtp.example.org","APNS_ENABLED=true","SMTP_PASSWORD=desired-sensitive-value"],"Secrets":[{"SecretName":"tt_oidc_client_secret","File":{"Name":"tt_oidc_client_secret","UID":"0","GID":"0","Mode":292}}]},"Networks":[{"Target":"network123"}]},"Mode":{"Replicated":{"Replicas":2}}}}]
JSON
  cp "$ST/service" "$ST/reconciled"
  mkdir -p "$D/web"; echo ok > "$D/web/ready"; echo ok > "$D/web/health"
}
# run_case ARGS...: runs the sandbox copy; output in $OUT, exit code in $RC.
run_case() {
  OUT="$(cd "$D/app" && PATH="$ROOT/bin:$PATH" ST="$ST" TMPDIR="$D/tmp" UPDATE_SELF_CHECK="${UPDATE_SELF_CHECK:-0}" MIGRATE_TIMEOUT="${MIGRATE_TIMEOUT:-4}" \
    bash ./update.sh "$@" 2>&1 </dev/null)"; RC=$?
}
check() { # check DESCRIPTION CONDITION-RESULT
  N=$((N + 1))
  if [ "$2" = 0 ]; then echo "ok   $1"; else echo "FAIL $1"; FAILS=$((FAILS + 1)); [ -z "${3:-}" ] || echo "     $3"; fi
}
has() { printf '%s' "$OUT" | grep -F -- "$1" >/dev/null; }
logged() { grep -qF -- "$1" "$ST/log" 2>/dev/null; }
env_image() { sed -n 's/^TIMETRACK_IMAGE=//p' "$1" | tail -n 1; }

# 1. The reported case: migrate service is missing -> restored from the stack file, update completes.
new_case missing 0
run_case --force --yes --tag "$NEW_TAG"
check "missing migrate: exit 0" "$RC" "rc=$RC"$'\n'"$OUT"
check "missing migrate: reported and restored" "$(has 'fehlt' && has 'wiederhergestellt' && echo 0 || echo 1)"
check "missing migrate: stack deploy keeps the running backend image and replicas" "$(logged "STACKDEPLOY TIMETRACK_IMAGE=${OLD_IMAGE}@sha256:0123456789abcdef BACKEND_REPLICAS=2" && echo 0 || echo 1)" "$(cat "$ST/log")"
check "missing migrate: job started with the new image" "$(logged "service update --detach --force --with-registry-auth --image ${NEW_IMAGE} timetrack_migrate" && echo 0 || echo 1)"
check "missing migrate: backend rolled to the new image" "$(logged "--image ${NEW_IMAGE} --force timetrack_backend" && echo 0 || echo 1)"
check "missing migrate: .env new, .env.bak old" "$([ "$(env_image "$D/app/.env")" = "$NEW_IMAGE" ] && [ "$(env_image "$D/app/.env.bak")" = "$OLD_IMAGE" ] && echo 0 || echo 1)"
check "missing migrate: ends with Fertig" "$(has 'Fertig nach' && echo 0 || echo 1)"
check "missing migrate: history line written" "$(grep -q 'ok mode=update' "$D/app/update-history.log" && echo 0 || echo 1)"

# 2. Idempotent re-run with --force: .env.bak must keep the OLD image.
run_case --force --yes --tag "$NEW_TAG"
check "force re-run: exit 0" "$RC" "$OUT"
check "force re-run: .env.bak still holds the old image" "$([ "$(env_image "$D/app/.env.bak")" = "$OLD_IMAGE" ] && echo 0 || echo 1)"
check "force re-run: no second stack deploy" "$([ "$(grep -c STACKDEPLOY "$ST/log")" = 1 ] && echo 0 || echo 1)"
run_case --yes --tag "$NEW_TAG"
check "same tag without --force: nothing to do" "$(has 'Nichts zu tun' && [ "$RC" = 0 ] && echo 0 || echo 1)"

# A run that failed after writing the env file must not be reported as current afterwards.
new_case stale 1
sed -i.orig "s|^TIMETRACK_IMAGE=.*|TIMETRACK_IMAGE=${NEW_IMAGE}|" "$D/app/.env"
run_case --yes --tag "$NEW_TAG"
check "env ahead of the running service: update runs again" "$([ "$RC" = 0 ] && ! has 'Nichts zu tun' && logged "--image ${NEW_IMAGE} timetrack_backend" && echo 0 || echo 1)" "$OUT"
new_case paused 1
sed -i.orig "s|^TIMETRACK_IMAGE=.*|TIMETRACK_IMAGE=${NEW_IMAGE}|" "$D/app/.env"
echo "${NEW_IMAGE}@sha256:0123" > "$ST/live_image"; echo paused > "$ST/ustate"
run_case --yes --tag "$NEW_TAG"
check "paused rollout: not reported as current, restarted" "$(! has 'Nichts zu tun' && logged "--image ${NEW_IMAGE} --force timetrack_backend" && echo 0 || echo 1)" "$OUT"

new_case stale_pinned 1
sed -i.orig "s|^TIMETRACK_IMAGE=.*|TIMETRACK_IMAGE=${NEW_IMAGE}|" "$D/app/.env"
echo "${NEW_IMAGE}@sha256:0123" > "$ST/live_image"; touch "$ST/pinned_exists"
echo "$OLD_IMAGE" > "$ST/pinned_image"; echo 1 > "$ST/pinned_replicas"; echo 1/1 > "$ST/pinned_ls"; echo '{}' > "$ST/pinned_spec"
run_case --yes --tag "$NEW_TAG"
check "pinned service behind: update runs again" "$(! has 'Nichts zu tun' && [ "$(cat "$ST/pinned_image")" = "$NEW_IMAGE" ] && echo 0 || echo 1)" "$OUT"

# 3. Migrate service exists, job completes.
new_case present 1 "done"
run_case --yes --tag "$NEW_TAG"
check "present migrate: exit 0, no stack deploy" "$([ "$RC" = 0 ] && ! logged STACKDEPLOY && echo 0 || echo 1)" "$OUT"
check "present migrate: confirmation prompt answered by --yes only" "$(has 'Rückfrage übersprungen' && echo 0 || echo 1)"

# 4. Migration hangs: loud timeout, backend untouched.
new_case hang 1 hang
MIGRATE_TIMEOUT=3 run_case --yes --tag "$NEW_TAG"
check "hanging migrate: exit 1 with German message" "$([ "$RC" = 1 ] && has 'nicht fertig' && has 'Hinweise' && echo 0 || echo 1)" "$OUT"
check "hanging migrate: backend not updated" "$(grep -q 'service update.*timetrack_backend' "$ST/log" && echo 1 || echo 0)"

# 5. Migration fails.
new_case failing 1 fail
run_case --yes --tag "$NEW_TAG"
check "failed migrate: exit 1, loud" "$([ "$RC" = 1 ] && has 'NICHT erfolgreich' && echo 0 || echo 1)" "$OUT"

# 6. Missing migrate and no stack file: loud error before anything is changed.
new_case nostack 0
rm "$D/app/stack.yaml"
run_case --yes --tag "$NEW_TAG"
check "no stack file: exit 1 with hint, .env untouched" "$([ "$RC" = 1 ] && has 'Stack-Datei' && [ "$(env_image "$D/app/.env")" = "$OLD_IMAGE" ] && echo 0 || echo 1)" "$OUT"

# 7. stack deploy fails: loud.
new_case stackfail 0; touch "$ST/stack_fail"
run_case --yes --tag "$NEW_TAG"
check "stack deploy failure: exit 1, message" "$([ "$RC" = 1 ] && has 'docker stack deploy ist fehlgeschlagen' && echo 0 || echo 1)" "$OUT"

# 8. An unexpected failing command is never silent (the original bug class).
new_case unexpected 1 "done"; touch "$ST/backend_update_fail"
run_case --yes --tag "$NEW_TAG"
check "unexpected failure: exit non-zero, reports step, command and code" "$([ "$RC" != 0 ] && has 'unerwartet beendet' && has 'Letzter Schritt' && has 'Fehlgeschlagener Befehl' && echo 0 || echo 1)" "$OUT"

# 9. Docker not usable: loud.
new_case nodocker 1; touch "$ST/info_fail"
run_case --yes --tag "$NEW_TAG"
check "docker daemon unreachable: exit 1, message" "$([ "$RC" = 1 ] && has 'docker info ist fehlgeschlagen' && echo 0 || echo 1)" "$OUT"

# 10. Dry run changes nothing.
new_case dry 0
run_case --dry-run --tag "$NEW_TAG"
check "dry run: exit 0, plan shown, migrate reported missing" "$([ "$RC" = 0 ] && has 'Trockenlauf' && has 'FEHLT' && echo 0 || echo 1)" "$OUT"
check "dry run: .env unchanged, no write calls" "$([ "$(env_image "$D/app/.env")" = "$OLD_IMAGE" ] && ! [ -f "$D/app/.env.bak" ] && ! logged 'service update' && ! logged 'stack deploy' && echo 0 || echo 1)"

# 11. Backup hook failure stops before the migration.
new_case backup 1
UPDATE_BACKUP_CMD=false run_case --yes --tag "$NEW_TAG"
check "backup command failure: exit 1, job not started" "$([ "$RC" = 1 ] && has 'UPDATE_BACKUP_CMD' && ! logged 'service update' && echo 0 || echo 1)" "$OUT"

# 12. Status.
new_case status 1
run_case --status
check "status healthy: exit 0" "$([ "$RC" = 0 ] && has 'alles in Ordnung' && echo 0 || echo 1)" "$OUT"
new_case status_bad 0
run_case --status
check "status with missing migrate: exit 1, PROBLEM line" "$([ "$RC" = 1 ] && has 'PROBLEM' && has "timetrack_migrate fehlt" && echo 0 || echo 1)" "$OUT"

# 13. Rollback to the previous image from .env.bak.
new_case rollback 1
run_case --yes --tag "$NEW_TAG"
run_case --rollback --yes
check "rollback: exit 0, .env back on the old image" "$([ "$RC" = 0 ] && [ "$(env_image "$D/app/.env")" = "$OLD_IMAGE" ] && echo 0 || echo 1)" "$OUT"
check "rollback: backend updated to the old image, migrate untouched" "$(logged "--image ${OLD_IMAGE} timetrack_backend" && [ "$(grep -c 'update.*timetrack_migrate' "$ST/log")" = 1 ] && echo 0 || echo 1)"
new_case rollback_none 1
run_case --rollback --yes
check "rollback without .env.bak: exit 1, message" "$([ "$RC" = 1 ] && has 'Keine Sicherung' && echo 0 || echo 1)" "$OUT"

# 14. Deployment lock: a Swarm config, one deploy at a time across all managers (deploy/swarm/lock.sh).
LOCKFILE=timetrack_deployment-lock
foreign_lock() { # created-epoch host pid
  mkdir -p "$ST/configs"; echo "cfg-$LOCKFILE|$1|setup.sh|$2|root|$3|-|foreign" > "$ST/configs/$LOCKFILE"; }
locked() { [ -f "$ST/configs/$LOCKFILE" ]; }
new_case lock 1
run_case --yes --tag "$NEW_TAG"
check "lock: taken for the update and released afterwards" "$([ "$RC" = 0 ] && logged "timetrack.lock.tool=update.sh" && ! locked && echo 0 || echo 1)" "$OUT"
new_case lock_busy 1; foreign_lock "$(date +%s)" other-manager 4242
run_case --yes --tag "$NEW_TAG"
check "lock of another manager: exit 1, holder named, nothing changed" "$([ "$RC" = 1 ] && has "Deploy-Sperre $LOCKFILE" && has 'other-manager' && locked && ! logged 'service update' && [ "$(env_image "$D/app/.env")" = "$OLD_IMAGE" ] && echo 0 || echo 1)" "$OUT"
run_case --rollback --tag "$NEW_TAG" --yes
check "lock of another manager: rollback refuses too" "$([ "$RC" = 1 ] && locked && ! logged 'service update' && echo 0 || echo 1)" "$OUT"
new_case lock_orphan 1; foreign_lock 1000000000 other-manager 4242
run_case --yes --tag "$NEW_TAG"
check "orphaned lock with --yes: not released" "$([ "$RC" = 1 ] && has 'verwaist' && locked && ! logged 'config rm' && echo 0 || echo 1)" "$OUT"
OUT="$(cd "$D/app" && printf 'freigeben\nj\n' | PATH="$ROOT/bin:$PATH" ST="$ST" TMPDIR="$D/tmp" UPDATE_SELF_CHECK=0 MIGRATE_TIMEOUT=4 bash ./update.sh --tag "$NEW_TAG" 2>&1)"; RC=$?
check "orphaned lock, confirmed by typing 'freigeben': released, update runs" "$([ "$RC" = 0 ] && logged "config rm cfg-$LOCKFILE" && ! locked && [ "$(env_image "$D/app/.env")" = "$NEW_IMAGE" ] && echo 0 || echo 1)" "$OUT"
new_case lock_hang 1 hang
run_case --yes --tag "$NEW_TAG"
check "unfinished migration keeps the lock" "$([ "$RC" = 1 ] && has 'bleibt bestehen' && locked && echo 0 || echo 1)" "$OUT"
run_case --force --yes --tag "$NEW_TAG"
check "next run while that migration runs: refused, no second job start" "$([ "$RC" = 1 ] && has 'Die Migration läuft' && [ "$(grep -c 'update.*timetrack_migrate' "$ST/log")" = 1 ] && echo 0 || echo 1)" "$OUT"
new_case lock_fail 1 fail
run_case --yes --tag "$NEW_TAG"
check "failed migration releases the lock" "$([ "$RC" = 1 ] && ! locked && echo 0 || echo 1)" "$OUT"
# --self-update fetches update.sh alone, so it carries the lock functions itself: the copy must not drift.
block() { sed -n '/^# BEGIN lock.sh$/,/^# END lock.sh$/p' "$1"; }
check "update.sh carries lock.sh unchanged" "$([ -n "$(block "$SRC/lock.sh")" ] && [ "$(block "$SRC/lock.sh")" = "$(block "$SRC/update.sh")" ] && echo 0 || echo 1)"

# 15. Self update from a file:// "deploy branch".
new_case selfupd 1
sed 's/^SCRIPT_VERSION=.*/SCRIPT_VERSION="9.9.9"/' "$SRC/update.sh" > "$D/remote.sh"
UPDATE_SCRIPT_URL="file://$D/remote.sh" run_case --self-update --yes
check "self-update: replaced, .prev kept, new version" "$([ "$RC" = 0 ] && grep -q '"9.9.9"' "$D/app/update.sh" && [ -f "$D/app/update.sh.prev" ] && has 'Bitte das Skript neu starten' && echo 0 || echo 1)" "$OUT"
UPDATE_SCRIPT_URL="file://$D/remote.sh" run_case --self-update --yes
check "self-update again: already current" "$([ "$RC" = 0 ] && has 'Bereits aktuell' && echo 0 || echo 1)" "$OUT"
head -n 20 "$SRC/update.sh" > "$D/truncated.sh"
cp "$SRC/update.sh" "$D/app/update.sh"
UPDATE_SCRIPT_URL="file://$D/truncated.sh" run_case --self-update --yes
check "self-update with truncated download: refused, script unchanged" "$([ "$RC" = 1 ] && has 'kein vollständiges update.sh' && cmp -s "$SRC/update.sh" "$D/app/update.sh" && echo 0 || echo 1)" "$OUT"
UPDATE_SCRIPT_URL="file://$D/remote.sh" run_case --self-update --dry-run
check "self-update --dry-run: nothing changed" "$([ "$RC" = 0 ] && cmp -s "$SRC/update.sh" "$D/app/update.sh" && echo 0 || echo 1)" "$OUT"
new_case hint 1
sed 's/^SCRIPT_VERSION=.*/SCRIPT_VERSION="9.9.9"/' "$SRC/update.sh" > "$D/remote.sh"
UPDATE_SELF_CHECK=1 UPDATE_SCRIPT_URL="file://$D/remote.sh" run_case --dry-run --tag "$NEW_TAG"
check "start hint: newer script announced, nothing replaced" "$(has 'anderes update.sh' && echo 0 || echo 1)" "$OUT"

# 16. Overlay files (--stack-override / STACK_OVERRIDE_FILES) reach `docker stack deploy` when the migrate service is restored.
sed -i.bak 's|echo "STACKDEPLOY TIMETRACK_IMAGE|echo "STACKDEPLOY ARGS=$args TIMETRACK_IMAGE|' "$ROOT/bin/docker"; rm -f "$ROOT/bin/docker.bak"
new_case overlay 0
echo "services: {}" > "$D/app/override.yaml"
run_case --force --yes --tag "$NEW_TAG" --stack-override override.yaml
check "overlay: passed after the stack file as second -c" "$(logged "stack.yaml -c override.yaml" && echo 0 || echo 1)" "$(cat "$ST/log")"
new_case overlayenv 0
echo "services: {}" > "$D/app/o1.yaml"; echo "services: {}" > "$D/app/o2.yaml"
STACK_OVERRIDE_FILES="o1.yaml o2.yaml" run_case --force --yes --tag "$NEW_TAG"
check "overlay via STACK_OVERRIDE_FILES: both files in order" "$(logged "-c o1.yaml -c o2.yaml" && echo 0 || echo 1)" "$(cat "$ST/log")"
new_case overlaymissing 0
run_case --force --yes --tag "$NEW_TAG" --stack-override nope.yaml
check "overlay missing: exit 1 with message, .env untouched" "$([ "$RC" = 1 ] && has 'Overlay-Datei nicht gefunden' && [ "$(env_image "$D/app/.env")" = "$OLD_IMAGE" ] && echo 0 || echo 1)" "$OUT"

# Drift checks run even for the same image and never disclose values.
new_case drift 1
sed 's/smtp.example.org/old.example.org/g; s/desired-sensitive-value/old-sensitive-value/g' "$ST/service" > "$ST/changed"
mv "$ST/changed" "$ST/service"
run_case --yes --tag sha-aaaaaaa
check "drift: same image blocks without explicit consent" "$([ "$RC" = 1 ] && has '--apply-stack-drift' && ! logged 'service update' && ! logged 'stack deploy' && echo 0 || echo 1)" "$OUT"
check "drift: variable names only, including secret-like variable" "$(has 'SMTP_HOST' && has 'SMTP_PASSWORD' && ! has 'old-sensitive-value' && ! has 'desired-sensitive-value' && ! has 'old.example.org' && echo 0 || echo 1)" "$OUT"
run_case --status
check "status: drift is unhealthy and read-only" "$([ "$RC" = 1 ] && has 'Konfigurationsdrift' && ! logged 'stack deploy' && echo 0 || echo 1)" "$OUT"
run_case --dry-run --apply-stack-drift --tag sha-aaaaaaa
check "dry run: reports drift without mutation" "$([ "$RC" = 0 ] && has 'Konfigurationsdrift' && ! logged 'stack deploy' && echo 0 || echo 1)" "$OUT"
run_case --yes --apply-stack-drift --tag sha-aaaaaaa
check "drift apply: deploys with exact running digest and replicas" "$([ "$RC" = 0 ] && logged "TIMETRACK_IMAGE=${OLD_IMAGE}@sha256:0123456789abcdef BACKEND_REPLICAS=2" && echo 0 || echo 1)" "$OUT"
run_case --status
check "drift apply: subsequent status is clean" "$([ "$RC" = 0 ] && has 'Keine Konfigurationsdrift' && echo 0 || echo 1)" "$OUT"

new_case envdrift 1
printf 'SMTP_HOST=changed.example.org\n' >> "$D/app/.env"
run_case --yes --tag sha-aaaaaaa
check "drift: .env is exported during render" "$([ "$RC" = 1 ] && has 'SMTP_HOST' && ! has 'changed.example.org' && echo 0 || echo 1)" "$OUT"

new_case overlaydrift 1
printf 'services:\n  backend:\n    environment:\n      APNS_ENABLED: "false"\n' > "$D/app/override.yaml"
run_case --status --stack-override override.yaml
check "drift: effective overlay changes are detected" "$([ "$RC" = 1 ] && has 'APNS_ENABLED' && logged '-c override.yaml' && echo 0 || echo 1)" "$OUT"

new_case structural 1
sed 's/tt_oidc_client_secret/tt_old/g; s/network123/unknown123/g; s/Replicas":2/Replicas":3/' "$ST/service" > "$ST/changed"
mv "$ST/changed" "$ST/service"
run_case --status
check "drift: secret mounts, replicas and network identities checked" "$([ "$RC" = 1 ] && has 'Secret-Zuordnungen' && has 'Replikazahl' && has 'Netzwerkzuordnungen' && echo 0 || echo 1)" "$OUT"

new_case missingsecret 0
touch "$ST/missing_secret"
run_case --yes --apply-stack-drift --tag "$NEW_TAG"
check "missing secret: actionable hint before any mutation" "$([ "$RC" = 1 ] && has 'tt_oidc_client_secret' && has 'setup.sh' && ! logged 'stack deploy' && ! logged 'service update' && [ ! -f "$D/app/.env.bak" ] && echo 0 || echo 1)" "$OUT"
run_case --status
check "missing secret: status is unhealthy" "$([ "$RC" = 1 ] && has 'Fehlende Swarm-Secrets' && echo 0 || echo 1)" "$OUT"

new_case renderfail 1
touch "$ST/config_fail"
run_case --yes --tag "$NEW_TAG"
check "render failure: fail closed without diagnostic values" "$([ "$RC" = 1 ] && has 'docker stack config' && ! has 'sensitive-render-error' && ! logged 'service update' && echo 0 || echo 1)" "$OUT"

# jq must fail clearly before any configuration or service mutation.
new_case missingjq 1
mkdir -p "$D/nojq"
for tool in bash env dirname date sed awk cat mkdir rm mktemp tr curl grep tail head sleep cp mv chmod wc cut; do
  ln -s "$(command -v "$tool")" "$D/nojq/$tool"
done
OUT="$(cd "$D/app" && PATH="$ROOT/bin:$D/nojq" ST="$ST" TMPDIR="$D/tmp" UPDATE_SELF_CHECK=0 bash ./update.sh --yes --tag "$NEW_TAG" 2>&1)"; RC=$?
check "missing jq: German error before mutation" "$([ "$RC" = 1 ] && has 'Die Driftprüfung benötigt jq' && ! logged 'stack deploy' && ! logged 'service update' && [ ! -f "$D/app/.env.bak" ] && echo 0 || echo 1)" "$OUT"

# 17. migrate-dir.sh: read-only comparison of an old, edited stack file with the new one.
new_case migrate 1
cp "$SRC/migrate-dir.sh" "$D/app/migrate-dir.sh"
sed 's/^      PWA_STATIC_DIR: .*/&\n      MY_LOCAL: "1"/' "$SRC/stack.yaml" > "$D/old-stack.yml"
printf 'TIMETRACK_IMAGE=x/y:z\nDB_HOST=h\n' > "$D/old.env"
before="$(cksum "$D/old-stack.yml" "$D/old.env" "$D/app/stack.yaml")"
OUT="$(bash "$D/app/migrate-dir.sh" --old-stack "$D/old-stack.yml" --old-env "$D/old.env" 2>&1)"; RC=$?
check "migrate-dir: local env key and missing required variable reported, exit 1" "$([ "$RC" = 1 ] && has 'MY_LOCAL' && has 'PUBLIC_BASE_URL' && echo 0 || echo 1)" "$OUT"
check "migrate-dir: changes no file" "$([ "$before" = "$(cksum "$D/old-stack.yml" "$D/old.env" "$D/app/stack.yaml")" ] && echo 0 || echo 1)"
OUT="$(bash "$D/app/migrate-dir.sh" --old-stack "$SRC/stack.yaml" --old-env "$SRC/stack.env.example" 2>&1)"; RC=$?
check "migrate-dir: identical stack and complete env: exit 0" "$([ "$RC" = 0 ] && has 'keine Auffälligkeiten' && echo 0 || echo 1)" "$OUT"

# 17b. Placement: backend-pinned (optional second service), placement drift, validation of the placement variables.
with_pinned() { # with_pinned REPLICAS: the stack runs backend-pinned (REPLICAS desired) on the old image
  touch "$ST/pinned_exists"; echo "$OLD_IMAGE@sha256:0123456789abcdef" > "$ST/pinned_image"
  echo "$1" > "$ST/pinned_replicas"; echo "$1/$1" > "$ST/pinned_ls"
}
new_case pinned_update 1
with_pinned 1
run_case --yes --tag "$NEW_TAG"
check "pinned: update moves backend-pinned to the new image too" "$([ "$RC" = 0 ] && [ "$(cat "$ST/pinned_image")" = "$NEW_IMAGE" ] && echo 0 || echo 1)" "$OUT"
check "pinned: the backend is updated before backend-pinned" "$(awk '/service update.*timetrack_backend$/ {b=NR} /service update.*timetrack_backend-pinned$/ {p=NR} END {exit !(b && p && b < p)}' "$ST/log" && echo 0 || echo 1)"
new_case pinned_idle 1
with_pinned 0
run_case --yes --tag "$NEW_TAG"
check "pinned: an idle backend-pinned (0 replicas) gets the image too, no extra rollout wait" "$([ "$RC" = 0 ] && [ "$(cat "$ST/pinned_image")" = "$NEW_IMAGE" ] && echo 0 || echo 1)" "$OUT"
new_case pinned_none 1
run_case --yes --tag "$NEW_TAG"
check "pinned: without backend-pinned nothing is updated for it" "$([ "$RC" = 0 ] && ! logged 'backend-pinned' || true; [ "$RC" = 0 ] && ! grep -q 'service update.*backend-pinned' "$ST/log" && echo 0 || echo 1)" "$OUT"
new_case pinned_rollback 1
with_pinned 1
run_case --yes --tag "$NEW_TAG"
run_case --rollback --yes
check "pinned: rollback moves backend-pinned back as well" "$([ "$RC" = 0 ] && [ "$(cat "$ST/pinned_image")" = "$OLD_IMAGE" ] && echo 0 || echo 1)" "$OUT"
new_case pinned_status 1
with_pinned 1
echo "$NEW_IMAGE" > "$ST/pinned_image"
run_case --status
check "status: backend-pinned on a different image than the backend is a PROBLEM" "$([ "$RC" = 1 ] && has 'backend-pinned' && has 'PROBLEM' && echo 0 || echo 1)" "$OUT"
new_case pinned_status_ok 1
with_pinned 1
run_case --status
check "status: backend-pinned on the same image is fine" "$([ "$RC" = 0 ] && has 'backend-pinned' && echo 0 || echo 1)" "$OUT"
new_case pinned_ls 1
with_pinned 1
run_case --yes --tag "$NEW_TAG"
check "rollout watch ignores the prefix-matching backend-pinned row of service ls" "$(! has 'Replikas=0/0' && echo 0 || echo 1)" "$OUT"

# Placement drift: constraints and preferences of the running backend versus the rendered stack.
new_case place_drift 1
python3 -I - "$ST" <<'PY'
import json, sys
st = sys.argv[1]
r = open(st + "/rendered").read().replace("    deploy:\n      replicas: 2\n",
    "    deploy:\n      replicas: 2\n      placement:\n        constraints:\n          - node.role==worker\n          - node.labels.reserved!=true\n        preferences:\n          - spread: node.labels.zone\n")
open(st + "/rendered", "w").write(r)
s = json.load(open(st + "/service"))
s[0]["Spec"]["TaskTemplate"]["Placement"] = {"Constraints": ["node.platform.os == linux"]}
json.dump(s, open(st + "/service", "w"))
PY
run_case --status
check "placement drift: changed constraints and preferences are reported" "$([ "$RC" = 1 ] && has 'Platzierung' && echo 0 || echo 1)" "$OUT"
python3 -I - "$ST" <<'PY'
import json, sys
st = sys.argv[1]
s = json.load(open(st + "/service"))
s[0]["Spec"]["TaskTemplate"]["Placement"] = {"Constraints": ["node.labels.reserved!=true", "node.role==worker"], "Preferences": [{"Spread": {"SpreadDescriptor": "node.labels.zone"}}]}
json.dump(s, open(st + "/service", "w"))
PY
run_case --status
check "placement drift: same set in another order is clean" "$([ "$RC" = 0 ] && has 'Keine Konfigurationsdrift' && echo 0 || echo 1)" "$OUT"

# The REAL stack.yaml rendered by the real `docker stack config` against fake running services (parser + comparison end to end).
real_render() { # real_render [VAR=value ...]: render deploy/swarm/stack.yaml with neutral fixtures into $ST/real_rendered
  env -i PATH="$PATH" HOME="$HOME" TIMETRACK_IMAGE="$OLD_IMAGE" DB_HOST=db.example.test PUBLIC_BASE_URL=https://tt.example.test \
    WEBAUTHN_RP_ID=tt.example.test WEBAUTHN_ORIGIN=https://tt.example.test "$@" docker stack config -c "$D/app/stack.yaml" > "$ST/real_rendered"
}
real_specs() { # real_specs 'backend constraints JSON' 'backend preferences JSON' pinned_replicas 'pinned constraint'
  jq --argjson c "$1" --argjson p "$2" '.[0].Spec.TaskTemplate.Placement={Constraints:$c,Preferences:$p}' "$ST/service" > "$ST/changed"; mv "$ST/changed" "$ST/service"
  touch "$ST/pinned_exists"; echo "$OLD_IMAGE" > "$ST/pinned_image"; echo "$3" > "$ST/pinned_replicas"; echo "$3/$3" > "$ST/pinned_ls"
  jq -n --argjson r "$3" --arg c "$4" '{TaskTemplate:{Placement:{Constraints:[$c]},ContainerSpec:{}},Mode:{Replicated:{Replicas:$r}}}' > "$ST/pinned_spec"
}
new_case real_default 1
real_render; check "real stack.yaml renders (default, no placement variables)" "$?"
real_specs '["node.platform.os == linux","node.labels.__exclude_unset__!=true"]' '[{"Spread":{"SpreadDescriptor":"node.platform.os"}}]' 0 'node.hostname==__pinning_disabled__'
run_case --status
check "real stack.yaml default: placement of backend and backend-pinned matches, parser ok" "$(! has 'Platzierung' && ! has 'Driftprüfung fehlgeschlagen' && echo 0 || echo 1)" "$OUT"
new_case real_optin 1
printf 'PINNED_NODE=worker-a\nPINNED_REPLICAS=1\nEXCLUDE_LABEL=reserved\nPLACEMENT_SPREAD=node.labels.zone\nPLACEMENT_CONSTRAINT_1=node.role==worker\n' >> "$D/app/.env"
real_render PINNED_NODE=worker-a PINNED_REPLICAS=1 EXCLUDE_LABEL=reserved PLACEMENT_SPREAD=node.labels.zone PLACEMENT_CONSTRAINT_1=node.role==worker
check "real stack.yaml renders (opt-in: pinned node, exclude label, spread, constraint)" "$?"
real_specs '["node.platform.os == linux","node.labels.__exclude_unset__!=true"]' '[{"Spread":{"SpreadDescriptor":"node.platform.os"}}]' 0 'node.hostname==__pinning_disabled__'
run_case --status
check "real stack.yaml opt-in vs. old services: backend AND backend-pinned placement drift reported" "$([ "$RC" = 1 ] && [ "$(printf '%s\n' "$OUT" | grep -c 'Platzierung')" = 2 ] && echo 0 || echo 1)" "$OUT"
real_specs '["node.platform.os == linux","node.role==worker","node.labels.reserved!=true"]' '[{"Spread":{"SpreadDescriptor":"node.labels.zone"}}]' 1 'node.hostname==worker-a'
run_case --status
check "real stack.yaml opt-in vs. matching services: no placement drift" "$(! has 'Platzierung' && ! has 'Driftprüfung fehlgeschlagen' && echo 0 || echo 1)" "$OUT"
new_case real_pinned_missing 1
printf 'PINNED_NODE=worker-a\nPINNED_REPLICAS=1\n' >> "$D/app/.env"
real_render PINNED_NODE=worker-a PINNED_REPLICAS=1
run_case --status
check "real stack.yaml: backend-pinned defined by the stack but missing in Swarm is drift (an old installation)" "$([ "$RC" = 1 ] && has 'backend-pinned' && has 'Platzierung' && echo 0 || echo 1)" "$OUT"

# Validation of the placement variables in .env (nothing is changed on failure).
new_case place_ok 1
printf 'PINNED_NODE=worker-a\nPINNED_REPLICAS=1\nEXCLUDE_LABEL=reserved\nPLACEMENT_SPREAD=node.labels.zone\nPLACEMENT_CONSTRAINT_1="node.role==worker"\nPLACEMENT_CONSTRAINT_2=node.labels.disk==ssd\n' >> "$D/app/.env"
run_case --dry-run --tag "$NEW_TAG"
check "placement vars: valid values pass" "$([ "$RC" = 0 ] && echo 0 || echo 1)" "$OUT"
for bad in 'PINNED_REPLICAS=1' 'PINNED_NODE=bad node' 'PINNED_NODE=w1\nPINNED_REPLICAS=x' 'PINNED_NODE=w1\nPINNED_REPLICAS=-1' 'EXCLUDE_LABEL=a b' 'PLACEMENT_SPREAD=zone' 'PLACEMENT_CONSTRAINT_2=nonsense' 'PLACEMENT_CONSTRAINT_3=node.role==worker,node.role==manager'; do
  new_case place_bad 1
  printf "$bad\n" >> "$D/app/.env"
  run_case --yes --tag "$NEW_TAG"
  check "placement vars: invalid '${bad//\\n/ + }' stops before any change" "$([ "$RC" = 1 ] && has 'Platzierung' && ! logged 'service update' && ! logged 'stack deploy' && [ "$(env_image "$D/app/.env")" = "$OLD_IMAGE" ] && echo 0 || echo 1)" "$OUT"
done
new_case place_warn 1
printf 'PINNED_NODE=worker-a\n' >> "$D/app/.env"
run_case --dry-run --tag "$NEW_TAG"
check "placement vars: PINNED_NODE without PINNED_REPLICAS warns (no container is pinned) but continues" "$([ "$RC" = 0 ] && has 'PINNED_REPLICAS' && echo 0 || echo 1)" "$OUT"
new_case place_zero 1
printf 'PINNED_REPLICAS=0\n' >> "$D/app/.env"
run_case --dry-run --tag "$NEW_TAG"
check "placement vars: PINNED_REPLICAS=0 without a node is fine (pinning off)" "$([ "$RC" = 0 ] && echo 0 || echo 1)" "$OUT"

# 18. migrate-dir.sh: .env proposal from an old stack file (no secret values, only keys the new stack takes from .env).
new_case proposal 1
cat > "$D/old2.yml" <<'YAML'
services:
  backend:
    environment:
      DB_HOST: ${DB_HOST}
      APNS_KEY_ID: ABCDE12345  # key id
      APNS_TEAM_ID: "ABCDE12345"
      APNS_BUNDLE_IDS: com.example.timetrack
      APNS_PRIVATE_KEY_FILE: /run/secrets/tt_apns_private_key
      SMTP_HOST: smtp.example.test
      SMTP_FROM_NAME: My Team
      SMTP_PASSWORD: do-not-print-this
      SMTP_USER: ${SMTP_USER}
YAML
printf 'TIMETRACK_IMAGE=x/y:z\nDB_HOST=h\nSMTP_USER=u\n' > "$D/old2.env"
OUT="$(bash "$SRC/migrate-dir.sh" --old-stack "$D/old2.yml" --old-env "$D/old2.env" 2>&1)"; RC=$?
check "proposal: literal values become .env lines" "$(has 'APNS_KEY_ID=ABCDE12345' && has 'APNS_BUNDLE_IDS=com.example.timetrack' && has 'SMTP_HOST=smtp.example.test' && has 'SMTP_FROM_NAME="My Team"' && echo 0 || echo 1)" "$OUT"
check "proposal: no secret value, no *_FILE line, nothing already in .env" "$(! has 'do-not-print-this' && ! has 'APNS_PRIVATE_KEY_FILE=' && ! has 'SMTP_USER=' && echo 0 || echo 1)" "$OUT"

# 19. (create-secrets.sh was replaced by setup.sh/settings.sh: tests in scripts/test-setup.sh)

# 20. docker-entrypoint.sh: placeholder or empty secret file leaves the variable unset; a real one is exported.
EP="$ROOT/ep"; mkdir -p "$EP"
sed "s|exec /app/App \"\$@\"|exec env|" "$SRC/../../scripts/docker-entrypoint.sh" > "$EP/entry.sh"
printf 'TIMETRACK_PLACEHOLDER_UNSET\n' > "$EP/ph"; : > "$EP/empty"; printf 'real-pass\n' > "$EP/real"
OUT="$(env -i PATH="$PATH" SMTP_PASSWORD_FILE="$EP/ph" OIDC_CLIENT_SECRET_FILE="$EP/empty" APNS_PRIVATE_KEY_FILE="$EP/real" sh "$EP/entry.sh" 2>&1)"; RC=$?
check "entrypoint: placeholder and empty files leave the variable unset, real file is exported" "$([ "$RC" = 0 ] && ! has 'SMTP_PASSWORD=' && ! has 'OIDC_CLIENT_SECRET=' && has 'APNS_PRIVATE_KEY=real-pass' && has 'SMTP_PASSWORD: secret is a placeholder' && echo 0 || echo 1)" "$OUT"

# 21. stack.yaml renders with the minimal required variables, with the example .env, and a missing required one fails (needs real docker).
if command -v docker >/dev/null 2>&1 && docker stack config --help >/dev/null 2>&1; then
  OUT="$(env -i PATH="$PATH" HOME="${HOME:-/}" TIMETRACK_IMAGE=x/y:z DB_HOST=db.example.test PUBLIC_BASE_URL=https://t.example.test WEBAUTHN_RP_ID=t.example.test WEBAUTHN_ORIGIN=https://t.example.test docker stack config -c "$SRC/stack.yaml" 2>&1)"; RC=$?
  check "stack.yaml: renders with only the required variables, all six secrets referenced" "$([ "$RC" = 0 ] && has 'tt_apns_private_key' && has 'tt_smtp_password' && has 'tt_oidc_client_secret' && has 'SMTP_ENABLED: ""' && echo 0 || echo 1)" "$OUT"
  OUT="$(env -i PATH="$PATH" HOME="${HOME:-/}" TIMETRACK_IMAGE=x/y:z DB_HOST=db.example.test docker stack config -c "$SRC/stack.yaml" 2>&1)"; RC=$?
  check "stack.yaml: missing required variables are a clear error" "$([ "$RC" != 0 ] && has 'required variable' && echo 0 || echo 1)" "$OUT"
  OUT="$( (set -a; . "$SRC/stack.env.example"; set +a; SMTP_HOST=smtp.example.test SMTP_PORT=465 SMTP_TLS=implicit SECRET_APNS_KEY_NAME=tt_apns_v2 docker stack config -c "$SRC/stack.yaml" -c "$SRC/override.example.yaml") 2>&1)"; RC=$?
  check "stack.yaml: filled .env, SMTP values and renamed secret reach the rendering, override example merges" "$([ "$RC" = 0 ] && has 'SMTP_PORT: "465"' && has 'name: tt_apns_v2' && echo 0 || echo 1)" "$OUT"
  # Feed genuine normalized YAML to the stub Swarm, including quotes, multiline values, null/empty,
  # custom secret file metadata, external/internal network names and default replicas.
  new_case normalized 1
  cat > "$D/input.yaml" <<'YAML'
version: '3.8'
services:
  backend:
    image: example/backend:test
    deploy:
      placement:
        constraints:
          - node.platform.os == linux
    environment:
      EMPTY: ""
      UNSET:
      QUOTED: 'a "quote", a backslash \ and colon: yes'
      SINGLE: "it's quoted"
      CONTROL: "\x01\a\v\e\N\L\P"
      TRAILING: "first\nsecond\n"
      MULTILINE: |-
        first
        second
    secrets:
      - source: oidc
        target: custom
        uid: '12'
        gid: '34'
        mode: 0400
    networks:
      - external
      - internal
secrets:
  oidc:
    external: true
    name: tt_oidc_client_secret
networks:
  external:
    external: true
    name: timetrack_default
  internal: {}
YAML
  docker stack config -c "$D/input.yaml" > "$ST/real_rendered"
  check "normalized YAML: real docker stack config succeeds" "$?"
  jq -n '[{Spec:{TaskTemplate:{ContainerSpec:{Env:["EMPTY=", "QUOTED=a \"quote\", a backslash \\ and colon: yes", "SINGLE=it\u0027s quoted", "CONTROL=\u0001\u0007\u000b\u001b\u0085\u2028\u2029", "TRAILING=first\nsecond\n", "MULTILINE=first\nsecond"],Secrets:[{SecretName:"tt_oidc_client_secret",File:{Name:"custom",UID:"12",GID:"34",Mode:256}}]},Networks:[{Target:"timetrack_internal"},{Target:"network123"}],Placement:{Constraints:["node.platform.os == linux"]}},Mode:{Replicated:{Replicas:1}}}}]' > "$ST/service"
  run_case --status
  check "normalized YAML: quoted/multiline/null/empty env, secret metadata and network names match" "$([ "$RC" = 0 ] && has 'Keine Konfigurationsdrift' && echo 0 || echo 1)" "$OUT"
  jq '.[0].Spec.TaskTemplate.ContainerSpec.Secrets[0].File.Mode=292 | .[0].Spec.TaskTemplate.ContainerSpec.Env += ["UNSET="]' "$ST/service" > "$ST/changed"
  mv "$ST/changed" "$ST/service"
  run_case --status
  check "normalized YAML: empty differs from unset and secret mode drift is detected" "$([ "$RC" = 1 ] && has 'UNSET' && has 'Secret-Zuordnungen' && echo 0 || echo 1)" "$OUT"

fi

# 20. "Was ist neu": the change list in the image label (written by scripts/image-changes.sh, like the CI does) is shown
# between the running and the new revision before the confirmation. A fake ghcr.io (the curl stub) serves the images.
REG="$ROOT/registry"; mkdir -p "$REG"
repo="$ROOT/changes-repo"; mkdir -p "$repo"
g() { git -C "$repo" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@" >/dev/null; }
cn=0
commit() { # commit FILE SUBJECT [BODY]
  cn=$((cn + 1)); mkdir -p "$repo/$(dirname "$1")"; echo "$cn" >> "$repo/$1"; g add -A
  GIT_AUTHOR_DATE="2026-12-0${cn}T10:00:00Z" GIT_COMMITTER_DATE="2026-12-0${cn}T10:00:00Z" g commit -q -m "$2" ${3:+-m "$3"}
}
g init -q -b main
commit Sources/a.swift "Ancient change before the running image"
commit Sources/b.swift "Running image change"
old_rev="$(git -C "$repo" rev-parse HEAD)"
commit Tests/c.swift "Cover the export with a test"
commit docs/STATUS.md "docs: status [skip ci]"
commit Sources/d.swift "Show the export button" "Neu: Export als CSV im Projektmenü
Neu: Export merkt sich das letzte Format"
g checkout -q -b side
commit Sources/e.swift "Fix the date parser for leap years"
g checkout -q main
GIT_AUTHOR_DATE="2026-12-08T10:00:00Z" GIT_COMMITTER_DATE="2026-12-08T10:00:00Z" g merge -q --no-ff side -m "Merge branch 'side'"
new_rev="$(git -C "$repo" rev-parse HEAD)"
(cd "$repo" && bash "$PWD_ROOT/scripts/image-changes.sh" --label) > "$ROOT/changes.label" 2>"$ROOT/changes.err"
check "image-changes.sh --label: one base64 line" "$([[ "$(cat "$ROOT/changes.label" 2>/dev/null)" =~ ^[A-Za-z0-9+/=]+$ ]] && echo 0 || echo 1)" "$(cat "$ROOT/changes.err")"

publish() { # publish TAG HEX REVISION [LABEL_VALUE_FILE]: manifest + config blob with the labels
  local labels="\"org.opencontainers.image.revision\":\"$3\""
  [ -z "${4:-}" ] || labels="$labels,\"dev.timetrack.changes\":\"$(cat "$4")\""
  printf '{"schemaVersion":2,"config":{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"sha256:%s","size":1},"layers":[]}' "$2" > "$REG/m-$1"
  printf '{"architecture":"amd64","config":{"Labels":{%s}}}' "$labels" > "$REG/b-sha256:$2"
}
hexa=$(printf 'a%.0s' $(seq 64)); hexb=$(printf 'b%.0s' $(seq 64))
publish "sha-${old_rev:0:7}" "$hexa" "$old_rev"
publish "sha-${new_rev:0:7}" "$hexb" "$new_rev" "$ROOT/changes.label"
whats_case() { # whats_case NAME RUNNING_TAG ARGS...: sandbox whose .env runs RUNNING_TAG
  local name="$1" running="$2"; shift 2
  new_case "$name" 1
  printf 'TIMETRACK_IMAGE=ghcr.io/example/timetrack-backend:%s\nPUBLIC_BASE_URL=file://%s/web\n' "$running" "$D" > "$D/app/.env"
  echo "ghcr.io/example/timetrack-backend:${running}@sha256:0123456789abcdef" > "$ST/live_image"
  run_case "$@"
}
whats_case whats "sha-${old_rev:0:7}" --dry-run --tag "sha-${new_rev:0:7}"
check "was ist neu: entries since the running revision, before the dry-run summary" "$([ "$RC" = 0 ] && has 'Was ist neu' && has '- Export als CSV im Projektmenü' && has '- Export merkt sich das letzte Format' \
  && has '- Fix the date parser for leap years' && ! has 'Running image change' && ! has 'Ancient change' && ! has 'Cover the export' && ! has 'docs: status' \
  && [ "$(printf '%s\n' "$OUT" | grep -nF 'Was ist neu' | head -1 | cut -d: -f1)" -lt "$(printf '%s\n' "$OUT" | grep -nF 'Trockenlauf' | head -1 | cut -d: -f1)" ] && echo 0 || echo 1)" "$OUT"

whats_case whatsyes "sha-${old_rev:0:7}" --yes --tag "sha-${new_rev:0:7}"
check "was ist neu: the real update shows the list before the confirmation step" "$([ "$RC" = 0 ] && has '- Export als CSV im Projektmenü' \
  && [ "$(printf '%s\n' "$OUT" | grep -nF -- '- Export als CSV' | head -1 | cut -d: -f1)" -lt "$(printf '%s\n' "$OUT" | grep -nF 'Bestätigen' | head -1 | cut -d: -f1)" ] && echo 0 || echo 1)" "$OUT"

# The running image has no revision label (old build): the commit comes from its sha- tag.
publish "sha-${old_rev:0:7}" "$hexa" ""
whats_case whatstag "sha-${old_rev:0:7}" --dry-run --tag "sha-${new_rev:0:7}"
check "was ist neu: running revision from the sha- tag when the label is missing" "$([ "$RC" = 0 ] && has '- Fix the date parser for leap years' && ! has 'Running image change' && echo 0 || echo 1)" "$OUT"
publish "sha-${old_rev:0:7}" "$hexa" "$old_rev"

# The running revision is older than the list: say so and show the newest entries.
(cd "$repo" && bash "$PWD_ROOT/scripts/image-changes.sh" --max 2 --label) > "$ROOT/changes-short.label"
publish "sha-${new_rev:0:7}" "$hexb" "$new_rev" "$ROOT/changes-short.label"
whats_case whatsold "sha-${old_rev:0:7}" --dry-run --tag "sha-${new_rev:0:7}"
check "was ist neu: running revision older than the list gives a hint and the newest entries" "$([ "$RC" = 0 ] && has 'nicht in der Liste' && has '- Fix the date parser for leap years' && echo 0 || echo 1)" "$OUT"

# New image without a list: hint, the update goes on.
publish "sha-${new_rev:0:7}" "$hexb" "$new_rev"
whats_case whatsnone "sha-${old_rev:0:7}" --dry-run --tag "sha-${new_rev:0:7}"
check "was ist neu: image without a list gives a hint, the dry run goes on" "$([ "$RC" = 0 ] && has 'keine Änderungsliste im Image' && has 'Trockenlauf' && echo 0 || echo 1)" "$OUT"

# Same tag (already current): no list.
whats_case whatssame "sha-${new_rev:0:7}" --dry-run --tag "sha-${new_rev:0:7}"
check "was ist neu: nothing shown when the tag does not change" "$([ "$RC" = 0 ] && ! has 'Was ist neu' && echo 0 || echo 1)" "$OUT"

echo
if [ "$FAILS" -eq 0 ]; then echo "test-update: all $N checks passed"; else echo "test-update: $FAILS of $N checks FAILED"; exit 1; fi
