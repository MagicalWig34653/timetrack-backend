#!/usr/bin/env bash
# shellcheck disable=SC2319  # "cmd; ok name $?" is the assertion idiom of this file: $? is the result of the test just above
# Offline tests for deploy/swarm/setup.sh and deploy/swarm/settings.sh: the real scripts run against a stub `docker`
# (stateful fake Swarm: secrets, stack deploys, services). No Swarm, no registry, no network.
# The interactive path (hidden password input) is driven through a real pseudo terminal. Usage: scripts/test-setup.sh
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
SRC="$PWD/deploy/swarm"
ROOT="$(mktemp -d)"; trap 'rm -rf "$ROOT"' EXIT
FAILS=0; N=0

mkdir -p "$ROOT/bin"
cat > "$ROOT/bin/docker" <<'STUB'
#!/usr/bin/env bash
# Fake Swarm. State in $ST: secrets/<name> (value), deploys.log (one line per stack deploy), log (every call, argv only).
echo "docker $*" >> "$ST/log"
args="$*"
[ "$1" = info ] && [ $# -eq 1 ] && exit 0
case "$1 $2" in
  "info --format")
    case "$args" in *LocalNodeState*ControlAvailable*) echo "active/true" ;; *LocalNodeState*) echo active ;; *ControlAvailable*) echo true ;; esac
    exit 0 ;;
  "config create")
    name="${*: -2:1}"; mkdir -p "$ST/configs"
    [ -f "$ST/configs/$name" ] && { echo "Error response from daemon: config $name already exists" >&2; exit 1; }
    cat >/dev/null; tool=""; host=""; user=""; pid=""; tag=""; token=""
    for a in "$@"; do case "$a" in
      timetrack.lock.tool=*) tool="${a#*=}" ;; timetrack.lock.host=*) host="${a#*=}" ;; timetrack.lock.user=*) user="${a#*=}" ;;
      timetrack.lock.pid=*) pid="${a#*=}" ;; timetrack.lock.tag=*) tag="${a#*=}" ;; timetrack.lock.token=*) token="${a#*=}" ;; esac; done
    echo "cfg-$name|$(date +%s)|$tool|$host|$user|$pid|$tag|$token" > "$ST/configs/$name"; echo "cfg-$name"; exit 0 ;;
  "config inspect") f="$ST/configs/${*: -1}"; [ -f "$f" ] && { cat "$f"; exit 0; }; echo "Error: no such config" >&2; exit 1 ;;
  "config rm") rm -f "$ST/configs/${3#cfg-}"; exit 0 ;;
  "secret inspect") [ -f "$ST/secrets/$3" ] && exit 0; echo "Error: no such secret: $3" >&2; exit 1 ;;
  "secret create")
    [ -f "$ST/secrets/$3" ] && { echo "Error: secret $3 already exists" >&2; exit 1; }
    if [ "$4" = "-" ]; then cat > "$ST/secrets/$3"; else cat "$4" > "$ST/secrets/$3"; fi
    echo "id-$3"; exit 0 ;;
  "secret rm")
    if [ -f "$ST/rm_busy" ] && [ "$(cat "$ST/rm_busy")" -gt 0 ]; then echo $(( $(cat "$ST/rm_busy") - 1 )) > "$ST/rm_busy"; echo "Error: secret $3 is in use by service" >&2; exit 1; fi
    { [ -f "$ST/inuse/$3" ] || [ -f "$ST/inuse_manual/$3" ] || { [ -f "$ST/inuse_all" ] && case "$3" in tt_smtp_password_*) true ;; *) false ;; esac; }; } && { echo "Error: secret $3 is in use by service" >&2; exit 1; }
    rm -f "$ST/secrets/$3"; echo "$3"; exit 0 ;;
  "secret ls") ls "$ST/secrets"; exit 0 ;;
  "stack deploy")
    # Like Swarm: every referenced external secret must exist, else the deploy is refused.
    used=""
    for v in SECRET_DB_PASSWORD_NAME:tt_db_password SECRET_STORAGE_KEY_NAME:tt_storage_secret_key SECRET_VAPID_KEY_NAME:tt_vapid_private_key \
             SECRET_SMTP_PASSWORD_NAME:tt_smtp_password SECRET_OIDC_CLIENT_SECRET_NAME:tt_oidc_client_secret SECRET_APNS_KEY_NAME:tt_apns_private_key; do
      vn="${v%%:*}"; n="${!vn-${v#*:}}"
      [ -f "$ST/secrets/$n" ] || { echo "secret not found: $n" >&2; exit 1; }
      used="$used $n"
    done
    echo "image=${TIMETRACK_IMAGE:-} replicas=${BACKEND_REPLICAS:-} db=${SECRET_DB_PASSWORD_NAME:-tt_db_password} smtp=${SECRET_SMTP_PASSWORD_NAME:-tt_smtp_password} tls=${DB_TLS:-} stack=${*: -1}" >> "$ST/deploys.log"
    echo "${TIMETRACK_IMAGE:-}" > "$ST/image"; echo "${BACKEND_REPLICAS:-1}" > "$ST/replicas"
    echo "${SECRET_SMTP_PASSWORD_NAME:-tt_smtp_password}" > "$ST/last_smtp"
    # Swarm's own update status: a rolled-back update (flag swarm_rollback, for a "bad" smtp secret) leaves the old tasks running.
    n=$(( $(cat "$ST/updcount" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$ST/updcount"
    if [ -f "$ST/swarm_rollback" ] && [ -f "$ST/bad_smtp_prefix" ] && case "${SECRET_SMTP_PASSWORD_NAME:-tt_smtp_password}" in "$(cat "$ST/bad_smtp_prefix")"*) true ;; *) false ;; esac; then
      echo "rollback_completed|T$n" > "$ST/updstat"; echo rolled > "$ST/rolled_back"
    else echo "completed|T$n" > "$ST/updstat"; rm -f "$ST/rolled_back"; fi
    # Swarm refuses to remove a secret that the deployed services reference: inuse/ mirrors the last deploy.
    rm -f "$ST/inuse/"*; for n in $used; do : > "$ST/inuse/$n"; done
    mkdir -p "$ST/tasks"; for sv in migrate backend; do echo $(( $(cat "$ST/tasks/$sv" 2>/dev/null || echo 0) + 1 )) > "$ST/tasks/$sv"; done
    exit 0 ;;
  "service inspect")
    [ -f "$ST/image" ] || { echo "Error: no such service" >&2; exit 1; }
    case "$args" in *UpdateStatus*) cat "$ST/updstat" 2>/dev/null ;; *ContainerSpec.Image*) cat "$ST/image" ;; *Replicated.Replicas*) cat "$ST/replicas" ;; *) echo abc ;; esac
    exit 0 ;;
  "service ps")
    sv="${3##*_}"
    case "$args" in *"--format {{.ID}}") [ -f "$ST/image" ] && echo mig-task; exit 0 ;; esac
    case "$args" in
      *" -q"*) echo "task-$sv-$(cat "$ST/tasks/$sv" 2>/dev/null || echo 1)"; exit 0 ;;
    esac
    pre_b=""; pre_m=""; case "$args" in *DesiredState*) pre_b="Running|"; pre_m="Complete|" ;; esac
    case "$3" in
      *_migrate) if [ -f "$ST/migrate_fail" ]; then echo "${pre_m}Failed 2 seconds ago"; else echo "${pre_m}Complete 1 second ago"; fi ;;
      *) # like docker: a finished older task is listed BEFORE the running one (flag stale_task)
         if [ -f "$ST/stale_task" ]; then if [ -n "$pre_b" ]; then echo "Shutdown|Complete 5 minutes ago"; else echo "Complete 5 minutes ago"; fi; fi
         # a backend only runs with replicas >= 1 and when the deployed smtp secret is not the "bad" one of the test
         if [ "$(cat "$ST/replicas" 2>/dev/null || echo 0)" -ge 1 ] && ! { [ -f "$ST/bad_smtp_prefix" ] && [ ! -f "$ST/swarm_rollback" ] && case "$(cat "$ST/last_smtp")" in "$(cat "$ST/bad_smtp_prefix")"*) true ;; *) false ;; esac; } && [ ! -f "$ST/backend_down" ]; then
           echo "${pre_b}Running 1 second ago"
         elif [ "$(cat "$ST/replicas" 2>/dev/null || echo 0)" -ge 1 ]; then echo "${pre_b}Failed 1 second ago"; fi ;;
    esac
    exit 0 ;;
  "service logs") # honours --tail N like docker
    [ -f "$ST/migrate_log" ] || exit 0
    tailn=""; case "$args" in *"--tail "*) tailn="${args##*--tail }"; tailn="${tailn%% *}" ;; esac
    if [ -n "$tailn" ]; then tail -n "$tailn" "$ST/migrate_log"; else cat "$ST/migrate_log"; fi
    exit 0 ;;
  "service update") sv="${*: -1}"; sv="${sv##*_}"; mkdir -p "$ST/tasks"; echo $(( $(cat "$ST/tasks/$sv" 2>/dev/null || echo 0) + 1 )) > "$ST/tasks/$sv"; exit 0 ;;
  "service ls") echo "x 1/1"; exit 0 ;;
esac
if [ "$1" = inspect ]; then
  state="$(cat "$ST/migrate_state" 2>/dev/null || echo complete)"
  echo "100 $state mig-task"; exit 0
fi
echo "stub docker: unhandled: $*" >&2; exit 1
STUB
chmod +x "$ROOT/bin/docker"
cat > "$ROOT/bin/curl" <<'STUB'
#!/usr/bin/env bash
[ -f "$ST/curl_fail" ] && exit 22
exit 0
STUB
chmod +x "$ROOT/bin/curl"
export PATH="$ROOT/bin:$PATH" SETUP_HEALTH_WAIT=0 SETUP_BACKEND_WAIT=2 SETUP_MIGRATE_WAIT=2 SETUP_SECRET_RM_WAIT=0

ok() { N=$((N + 1)); if [ "$2" = 0 ]; then echo "ok $N - $1"; else echo "NOT OK $N - $1"; FAILS=$((FAILS + 1)); fi; }
has() { grep -qF -- "$2" "$1" 2>/dev/null; }
hasnt() { ! grep -qF -- "$2" "$1" 2>/dev/null; }
new_case() { # name -> sets ST, W (working copy of deploy/swarm), A (answers file)
  ST="$ROOT/$1/st"; W="$ROOT/$1/swarm"; mkdir -p "$ST/secrets" "$ST/inuse" "$ST/inuse_manual" "$W"; export ST
  cp "$SRC"/*.sh "$SRC/stack.yaml" "$W/" 2>/dev/null; cp "$SRC/stack.env.example" "$W/" 2>/dev/null
  A="$ROOT/$1/answers"; : > "$A"
}
base_answers() {
  cat >> "$A" <<'EOF'
DB_HOST=db.example.test
PUBLIC_DOMAIN=timetrack.example.test
TRUSTED_PROXY_CIDRS=10.0.0.0/24
DB_PASSWORD=Sup3r-Geheim-DB-Passwort
EOF
}
run_setup() { (cd "$W" && ./setup.sh --non-interactive --yes "$@") >"$ROOT/out" 2>&1; }

# ---- 1. first run: entered + generated + placeholder secrets, no secret value anywhere but stdin of docker -----------------
new_case c1; base_answers; echo "SMTP_HOST=smtp.example.test" >> "$A"; echo "SMTP_FROM=noreply@example.test" >> "$A"
echo "SMTP_USER=mailer" >> "$A"; echo "SMTP_PASSWORD=Mail-Passwort-123" >> "$A"
run_setup --answers-file "$A" --env-file "$W/.env"; rc=$?
ok "first run succeeds ($rc)" "$rc"; [ "$rc" = 0 ] || sed 's/^/    /' "$ROOT/out" | tail -15
[ -f "$W/.env" ]; ok ".env written" $?
[ "$(ls -l "$W/.env" | cut -c1-10)" = "-rw-------" ]; ok ".env has mode 600" $?
[ "$(cat "$ST/secrets/tt_db_password" 2>/dev/null)" = "Sup3r-Geheim-DB-Passwort" ]; ok "database password entered -> secret tt_db_password" $?
[ "$(printf '%s' "$(cat "$ST/secrets/tt_storage_secret_key")" | base64 -d | wc -c | tr -d ' ')" = 32 ]; ok "storage key generated (32 bytes base64)" $?
[ "$(wc -c < "$ST/secrets/tt_vapid_private_key" | tr -d ' ')" = 43 ]; ok "VAPID key generated (43 characters)" $?
[ "$(cat "$ST/secrets/tt_smtp_password")" = "Mail-Passwort-123" ]; ok "SMTP password entered -> real secret" $?
[ "$(cat "$ST/secrets/tt_oidc_client_secret")" = TIMETRACK_PLACEHOLDER_UNSET ]; ok "OIDC secret is a placeholder" $?
[ "$(cat "$ST/secrets/tt_apns_private_key")" = TIMETRACK_PLACEHOLDER_UNSET ]; ok "APNs secret is a placeholder" $?
hasnt "$W/.env" "Sup3r-Geheim" && hasnt "$W/.env" "Mail-Passwort"; ok "no secret value in .env" $?
hasnt "$ROOT/out" "Sup3r-Geheim" && hasnt "$ROOT/out" "Mail-Passwort"; ok "no secret value in the output" $?
hasnt "$ST/log" "Sup3r-Geheim" && hasnt "$ST/log" "Mail-Passwort" && hasnt "$ST/log" "$(cat "$ST/secrets/tt_vapid_private_key")"; ok "no secret value in any docker argument" $?
has "$W/.env" "PUBLIC_BASE_URL=https://timetrack.example.test" && has "$W/.env" "WEBAUTHN_RP_ID=timetrack.example.test" && has "$W/.env" "DB_HOST=db.example.test"; ok "public address and database host derived/written" $?
has "$W/.env" "SECRET_DB_PASSWORD_NAME=tt_db_password"; ok "secret names are written to .env" $?
[ "$(grep -c . "$ST/deploys.log")" = 2 ] && has "$ST/deploys.log" "replicas=0" && tail -n 1 "$ST/deploys.log" | grep -q "replicas=1"; ok "deploy: migrate first with 0 replicas, then the backend" $?

# ---- 2. idempotent re-run keeps every secret -------------------------------------------------------------------------------
cp "$ST/secrets/tt_storage_secret_key" "$ROOT/key.before"
run_setup --env-file "$W/.env"; rc=$?
ok "second run without answers succeeds ($rc)" "$rc"; [ "$rc" = 0 ] || sed 's/^/    /' "$ROOT/out" | tail -15
cmp -s "$ST/secrets/tt_storage_secret_key" "$ROOT/key.before"; ok "second run does not touch the generated key" $?
[ "$(grep -c 'docker secret create' "$ST/log")" = 6 ]; ok "secrets were created exactly once (6 creates in total)" $?

# ---- 3. migration: legacy .env + old tt_* secrets (also a renamed _2 secret) ------------------------------------------------
new_case c3
for n in tt_db_password tt_storage_secret_key tt_vapid_private_key tt_smtp_password tt_oidc_client_secret_2 tt_apns_private_key; do printf 'old-%s' "$n" > "$ST/secrets/$n"; done
cat > "$W/.env" <<'EOF'
TIMETRACK_IMAGE=ghcr.io/example/timetrack-backend:sha-1234567
DB_HOST=db.old.example.test
PUBLIC_BASE_URL=https://old.example.test
WEBAUTHN_RP_ID=old.example.test
WEBAUTHN_ORIGIN=https://old.example.test
SECRET_OIDC_CLIENT_SECRET_NAME=tt_oidc_client_secret_2
OIDC_ISSUER=https://idp.example.test
OIDC_CLIENT_ID=timetrack
EOF
cp "$W/.env" "$ROOT/c3.env.orig"
(cd "$W" && ./setup.sh --non-interactive --yes) >"$ROOT/out" 2>&1; rc=$?
ok "legacy .env is migrated in place ($rc)" "$rc"; [ "$rc" = 0 ] || sed 's/^/    /' "$ROOT/out" | tail -15
has "$W/.env" "DB_HOST=db.old.example.test" && has "$W/.env" "WEBAUTHN_RP_ID=old.example.test" && has "$W/.env" "OIDC_CLIENT_ID=timetrack"; ok "legacy values kept in .env" $?
has "$W/.env" "SECRET_OIDC_CLIENT_SECRET_NAME=tt_oidc_client_secret_2"; ok "renamed legacy secret name kept" $?
has "$W/.env" "DB_TLS=required"; ok "an old .env without DB_TLS keeps the connection behaviour it had (required)" $?
[ "$(cat "$ST/secrets/tt_db_password")" = old-tt_db_password ] && [ "$(grep -c 'docker secret create' "$ST/log")" = 0 ]; ok "existing secrets adopted, nothing re-created or overwritten" $?
bak="$(ls "$W"/.env.bak.* 2>/dev/null | head -n 1)"; [ -n "$bak" ] && cmp -s "$bak" "$ROOT/c3.env.orig"; ok "a copy of the old .env stays as .env.bak.<time>" $?
[ ! -e "$W/.env.legacy" ]; ok ".env keeps its place: no dead path, no rename" $?
has "$ST/deploys.log" "db=tt_db_password"; ok "deploy ran with the adopted names" $?

# 3b. the first version of these scripts wrote stack.env: it moves to .env
new_case c3b; base_answers; run_setup --answers-file "$A" --env-file "$W/stack.env" >/dev/null
(cd "$W" && ./setup.sh --non-interactive --yes) >"$ROOT/out" 2>&1; rc=$?
[ "$rc" = 0 ] && [ -f "$W/.env" ] && [ -f "$W/stack.env.legacy" ] && [ ! -f "$W/stack.env" ] && has "$W/.env" "DB_HOST=db.example.test"; ok "stack.env of the first version moves to .env (stack.env.legacy kept) ($rc)" $?

# ---- 4. a stale env file with a missing secret is repaired (placeholder for optional, error for required) ------------------
new_case c4; base_answers; run_setup --answers-file "$A" --env-file "$W/.env" --no-deploy; rc=$?
ok "--no-deploy creates secrets and env but no deploy ($rc)" "$rc"; [ ! -s "$ST/deploys.log" ] 2>/dev/null; ok "--no-deploy does not deploy" $?
new_case c4b; : > "$A"; echo "DB_HOST=db.example.test" >> "$A"; echo "PUBLIC_DOMAIN=timetrack.example.test" >> "$A"
run_setup --answers-file "$A" --env-file "$W/.env"; rc=$?
[ "$rc" != 0 ] && has "$ROOT/out" "DB_PASSWORD"; ok "non-interactive without a database password fails and names it" $?
[ -z "$(ls "$ST/secrets")" ]; ok "nothing is created when the required secret is missing" $?

# ---- 5. dry run touches nothing ---------------------------------------------------------------------------------------------
new_case c5; base_answers; run_setup --answers-file "$A" --env-file "$W/.env" --dry-run; rc=$?
[ "$rc" = 0 ] && [ ! -f "$W/.env" ] && [ -z "$(ls "$ST/secrets")" ]; ok "--dry-run writes and creates nothing ($rc)" $?
hasnt "$ROOT/out" "Sup3r-Geheim"; ok "--dry-run does not print secrets" $?

# ---- 6. interactive: hidden prompts on a real terminal ----------------------------------------------------------------------
new_case c6
cat > "$ROOT/ptydrive.py" <<'PY'
import os, pty, re, select, sys, time
cwd, = sys.argv[1:2]
answers = [  # (prompt regex, answer); every other prompt gets Enter = default
    (r"Datenbank-Host", "db.pty.example.test"),
    (r"Datenbank-Passwort \(Eingabe", "Pty-Geheim-Passwort"),
    (r"Datenbank-Passwort \(Wiederholung", "Pty-Geheim-Passwort"),
    (r"Öffentliche Domain", "pty.example.test"),
    (r"Trusted-Proxy-Netze", "10.9.0.0/24"),
]
pid, fd = pty.fork()
if pid == 0:
    os.chdir(cwd); os.execv("./setup.sh", ["./setup.sh", "--no-deploy", "--env-file", ".env"])
buf = b""; out = b""; deadline = time.time() + 60; last = 0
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
        ans = "\n"
        for rx, a in answers:
            if re.search(rx, tail.splitlines()[-1] if tail.splitlines() else tail): ans = a + "\n"; break
        if re.search(r"Fortfahren|Anlegen|Zusammenfassung|bestätigen|\[J/n\]", tail): ans = "j\n"
        if re.search(r"\[j/N\]", tail): ans = "n\n"
        time.sleep(0.3)  # a human needs a moment too: read -s switches the echo off right after the prompt
        os.write(fd, ans.encode()); last = len(text)
try: _, st = os.waitpid(pid, 0)
except ChildProcessError: st = 0
sys.stdout.write(out.decode("utf-8", "replace")); sys.exit(os.waitstatus_to_exitcode(st))
PY
python3 "$ROOT/ptydrive.py" "$W" >"$ROOT/out" 2>&1; rc=$?
ok "interactive run completes on a terminal ($rc)" "$rc"; [ "$rc" = 0 ] || sed 's/^/    /' "$ROOT/out" | tail -25
[ "$(cat "$ST/secrets/tt_db_password" 2>/dev/null)" = "Pty-Geheim-Passwort" ]; ok "typed database password became the secret" $?
hasnt "$ROOT/out" "Pty-Geheim"; ok "typed password was not echoed" $?
has "$W/.env" "DB_HOST=db.pty.example.test" && has "$W/.env" "WEBAUTHN_RP_ID=pty.example.test"; ok "typed answers are in .env" $?

# ---- 7. settings.sh: show and rotation --------------------------------------------------------------------------------------
new_case c7; base_answers; echo "SMTP_HOST=smtp.example.test" >> "$A"; echo "SMTP_FROM=n@example.test" >> "$A"; echo "SMTP_PASSWORD=Alt-Mail-Pw" >> "$A"
run_setup --answers-file "$A" --env-file "$W/.env" >/dev/null
st() { (cd "$W" && ./settings.sh --env-file "$W/.env" "$@") >"$ROOT/out" 2>&1; }
st show; rc=$?
ok "settings show works ($rc)" "$rc"; has "$ROOT/out" "tt_db_password" && hasnt "$ROOT/out" "Sup3r-Geheim"; ok "show lists secret names, never values" $?
st secret-rotate smtp --value-file <(printf 'Neu-Mail-Pw'); rc=$?
ok "rotate smtp succeeds ($rc)" "$rc"; [ "$rc" = 0 ] || sed 's/^/    /' "$ROOT/out" | tail -15
new_name="$(sed -n 's/^SECRET_SMTP_PASSWORD_NAME=//p' "$W/.env")"
[[ "$new_name" =~ ^tt_smtp_password_[0-9]{14}$ ]] && [ "$(cat "$ST/secrets/$new_name")" = "Neu-Mail-Pw" ]; ok "rotation creates a new timestamped secret and points .env at it ($new_name)" $?
[ ! -f "$ST/secrets/tt_smtp_password" ]; ok "the old secret is removed after the rollout" $?
tail -n 1 "$ST/deploys.log" | grep -q "smtp=$new_name" && tail -n 1 "$ST/deploys.log" | grep -q "replicas=1"; ok "apply re-deployed with the new name and the running replica count" $?
hasnt "$ST/log" "Neu-Mail-Pw"; ok "rotated value never in a docker argument" $?
touch "$ST/inuse_manual/$new_name"
st secret-rotate smtp --value-file <(printf 'Dritt-Pw'); rc=$?
ok "rotation succeeds even if the old secret cannot be removed yet ($rc)" "$rc"; has "$ROOT/out" "nicht entfernt"; ok "a kept old secret is reported" $?
rm -f "$ST/inuse_manual/$new_name"
st secret-rotate db --value-file <(printf 'Neues-DB-Pw'); rc=$?
ok "rotate db succeeds ($rc)" "$rc"; has "$ROOT/out" "ALTER USER" && hasnt "$ROOT/out" "Neues-DB-Pw"; ok "rotate db explains the database step without printing the value" $?
st secret-rotate storage; rc=$?
[ "$rc" != 0 ] && has "$ROOT/out" "--accept-data-loss"; ok "rotating the storage key is refused without --accept-data-loss" $?
old_vapid="$(cat "$ST/secrets/tt_vapid_private_key")"
st secret-rotate vapid --yes; rc=$?
vname="$(sed -n 's/^SECRET_VAPID_KEY_NAME=//p' "$W/.env")"
[ "$rc" = 0 ] && [ "$(wc -c < "$ST/secrets/$vname" | tr -d ' ')" = 43 ] && [ "$(cat "$ST/secrets/$vname")" != "$old_vapid" ]; ok "rotate vapid generates a new random key ($vname)" $?
st set PUBLISHED_PORT=19090; rc=$?
[ "$rc" = 0 ] && has "$W/.env" "PUBLISHED_PORT=19090"; ok "settings set writes a validated value ($rc)" $?
st set NO_SUCH_KEY=1; rc=$?
[ "$rc" != 0 ]; ok "settings set rejects an unknown key" $?
st set 'DB_HOST=bad value;rm'; rc=$?
[ "$rc" != 0 ]; ok "settings set rejects an unsafe value" $?

# ---- 8. update.sh finds .env (and still the older stack.env) -----------------------------------------------------------------
new_case c8; base_answers; run_setup --answers-file "$A" --env-file "$W/.env" >/dev/null
(cd "$W" && ./update.sh --status --no-self-check --dry-run) >"$ROOT/out" 2>&1
hasnt "$ROOT/out" "Keine .env gefunden"; ok "update.sh locates .env next to the script" $?
mv "$W/.env" "$W/stack.env"; (cd "$W" && ./update.sh --status --no-self-check --dry-run) >"$ROOT/out" 2>&1
hasnt "$ROOT/out" "Keine .env gefunden" && has "$ROOT/out" "älterer Name"; ok "update.sh still reads the older stack.env and says so" $?
grep -q "create-secrets" "$SRC/update.sh" "$SRC/stack.yaml" 2>/dev/null && r=1 || r=0; ok "no reference to create-secrets.sh is left in update.sh/stack.yaml" $r
[ ! -e "$SRC/create-secrets.sh" ]; ok "create-secrets.sh is gone" $?

# ---- 9. B1: the defaults work against a database without TLS ---------------------------------------------------------------
new_case c9; base_answers; run_setup --answers-file "$A" --env-file "$W/.env"; rc=$?
[ "$rc" = 0 ] && has "$W/.env" "DB_TLS=off" && tail -n 1 "$ST/deploys.log" | grep -q "tls=off"; ok "default answers: DB_TLS=off is written and deployed ($rc)" $?
grep -q 'DB_TLS:-off' "$SRC/stack.yaml" && ! grep -q 'DB_TLS:-required' "$SRC/stack.yaml"; ok "stack.yaml defaults to DB_TLS=off" $?
grep -q '^DB_TLS=off' "$SRC/stack.env.example"; ok "the env template says DB_TLS=off" $?

# ---- 10. B2: a failed first run can be repeated -----------------------------------------------------------------------------
new_case c10; base_answers; echo "DB_TLS=required" >> "$A"
: > "$ST/migrate_fail"; printf 'ERROR CERTIFICATE_VERIFY_FAILED: self-signed certificate\n' > "$ST/migrate_log"
run_setup --answers-file "$A" --env-file "$W/.env"; rc=$?
[ "$rc" != 0 ] && ! has "$ROOT/out" "Fertig"; ok "migration failure: exit code != 0 and no success message ($rc)" $?
has "$ROOT/out" "TLS" && has "$ROOT/out" "'off'"; ok "the output names the real cause (TLS) and the way out" $?
[ "$(grep -c . "$ST/deploys.log")" = 1 ] && has "$ST/deploys.log" "replicas=0"; ok "the backend was not started after a failed migration" $?
# second run: a corrected answer (DB_TLS=off), migration works now -> the backend starts (it was stuck at 0 replicas before)
rm -f "$ST/migrate_fail" "$ST/migrate_log"; sed -i.bak 's/^DB_TLS=required$/DB_TLS=off/' "$A"
run_setup --answers-file "$A" --env-file "$W/.env"; rc=$?
[ "$rc" = 0 ] && tail -n 1 "$ST/deploys.log" | grep -q "replicas=1" && tail -n 1 "$ST/deploys.log" | grep -q "tls=off"; ok "repeat after the failure starts the backend with the corrected TLS setting ($rc)" $?
[ "$(cat "$ST/replicas")" = 1 ]; ok "the running replica count is 1, not the 0 of the failed run" $?
# a wrong database password: the repeat with the right one replaces the secret
new_case c10b; base_answers; sed -i.bak 's/^DB_PASSWORD=.*/DB_PASSWORD=Falsches-Passwort-1/' "$A"
: > "$ST/migrate_fail"; # the cause line is far above the last lines of a real log (the migration keeps retrying and logging)
{ printf "ERROR Access denied for user 'timetrack'@'10.0.0.5' (using password: YES)\n"; i=0; while [ $i -lt 300 ]; do echo "retry $i: waiting for the database"; i=$((i + 1)); done; } > "$ST/migrate_log"
run_setup --answers-file "$A" --env-file "$W/.env"; rc=$?
[ "$rc" != 0 ] && has "$ROOT/out" "Die Datenbank lehnt Benutzer oder Passwort ab"; ok "wrong password: the run fails and shows the cause message although the log is long ($rc)" $?
rm -f "$ST/migrate_fail" "$ST/migrate_log"; sed -i.bak 's/^DB_PASSWORD=.*/DB_PASSWORD=Richtiges-Passwort-2/' "$A"
run_setup --answers-file "$A" --env-file "$W/.env"; rc=$?
newdb="$(sed -n 's/^SECRET_DB_PASSWORD_NAME=//p' "$W/.env")"
[ "$rc" = 0 ] && [[ "$newdb" =~ ^tt_db_password_[0-9]{14}$ ]] && [ "$(cat "$ST/secrets/$newdb")" = "Richtiges-Passwort-2" ]; ok "the corrected password replaces the secret ($newdb) and the run succeeds ($rc)" $?
[ ! -f "$ST/secrets/tt_db_password" ]; ok "the old (wrong) database secret is removed" $?
hasnt "$ROOT/out" "Richtiges-Passwort"; ok "the new password is not printed" $?
# the backend never gets Running: not a success
new_case c10c; base_answers; : > "$ST/backend_down"
run_setup --answers-file "$A" --env-file "$W/.env"; rc=$?
[ "$rc" != 0 ] && ! has "$ROOT/out" "Fertig"; ok "backend not Running: exit code != 0, no success message ($rc)" $?
new_case c10d; base_answers; : > "$ST/curl_fail"
run_setup --answers-file "$A" --env-file "$W/.env"; rc=$?
[ "$rc" != 0 ] && ! has "$ROOT/out" "Fertig"; ok "/ready not answering: exit code != 0, no success message ($rc)" $?

# ---- 11. B5: the dry run on an existing installation shows the real plan ----------------------------------------------------
new_case c11; base_answers; run_setup --answers-file "$A" --env-file "$W/.env" >/dev/null
echo "DB_HOST=db.example.test" > "$A"
run_setup --answers-file "$A" --env-file "$W/.env" --dry-run; rc=$?
[ "$rc" = 0 ] && [ "$(grep -c 'vorhanden, unverändert' "$ROOT/out")" = 6 ]; ok "dry run on an existing stack: all six secrets 'vorhanden, unverändert', no password asked ($rc)" $?
hasnt "$ROOT/out" "wird angelegt"; ok "dry run on an existing stack announces nothing that would be created" $?
cols="$(python3 -I -c 'import sys
rows=[l for l in open(sys.argv[1], encoding="utf-8") if "vorhanden, unverändert" in l and l.startswith("  ") and "tt_" in l and not l.startswith("[")]
print(len({l.index("tt_") for l in rows}), len(rows))' "$ROOT/out")"
c1="$cols"; c2="1 6"
[ -n "$c1" ] && [ "$c1" = "$c2" ]; ok "summary columns line up despite umlauts" $?

# ---- 12. B6: the APNs key can be given as content, not only as a path ---------------------------------------------------------
new_case c12; base_answers
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$ROOT/apns.p8" 2>/dev/null
{ echo "APNS_KEY_ID=ABCDE12345"; echo "APNS_TEAM_ID=ABCDE12345"; echo "APNS_BUNDLE_IDS=com.example.timetrack"
  printf 'APNS_PRIVATE_KEY=%s\n' "$(awk '{printf "%s\\n", $0}' "$ROOT/apns.p8")"; } >> "$A"
run_setup --answers-file "$A" --env-file "$W/.env"; rc=$?
[ "$rc" = 0 ] && [ "$(cat "$ST/secrets/tt_apns_private_key")" = "$(cat "$ROOT/apns.p8")" ]; ok "APNS_PRIVATE_KEY (content) becomes the APNs secret ($rc)" $?
hasnt "$ROOT/out" "BEGIN PRIVATE KEY" && hasnt "$W/.env" "BEGIN PRIVATE KEY"; ok "the pasted key appears neither in the output nor in .env" $?
cat > "$ROOT/ptypaste.py" <<'PY'
import os, pty, select, sys, time
cwd, p8 = sys.argv[1:3]
pid, fd = pty.fork()
if pid == 0:
    os.chdir(cwd); os.execv("./settings.sh", ["./settings.sh", "--env-file", ".env", "secret-rotate", "apns", "--no-apply"])
buf = b""; sent = False; deadline = time.time() + 30
while time.time() < deadline:
    r, _, _ = select.select([fd], [], [], 0.3)
    if r:
        try: d = os.read(fd, 4096)
        except OSError: break
        if not d: break
        buf += d
    if not sent and b"einf" in buf and buf.rstrip().endswith(b":"):
        time.sleep(0.3)
        for line in open(p8).read().splitlines(): os.write(fd, (line + "\n").encode()); time.sleep(0.05)
        sent = True
try: _, st = os.waitpid(pid, 0)
except ChildProcessError: st = 0
sys.stdout.write(buf.decode("utf-8", "replace")); sys.exit(os.waitstatus_to_exitcode(st))
PY
python3 "$ROOT/ptypaste.py" "$W" "$ROOT/apns.p8" >"$ROOT/out" 2>&1; rc=$?
an="$(sed -n 's/^SECRET_APNS_KEY_NAME=//p' "$W/.env")"
[ "$rc" = 0 ] && [[ "$an" =~ ^tt_apns_private_key_[0-9]{14}$ ]] && [ "$(cat "$ST/secrets/$an")" = "$(cat "$ROOT/apns.p8")" ]; ok "settings.sh secret-rotate apns: pasted content (hidden) becomes the secret ($rc)" $?
! grep -q "BEGIN PRIVATE KEY" "$ROOT/out"; ok "the pasted key is not echoed" $?

# ---- 13. B8: a failed rotation reports exactly what is left -------------------------------------------------------------------
new_case c13; base_answers; echo "SMTP_HOST=smtp.example.test" >> "$A"; echo "SMTP_FROM=n@example.test" >> "$A"; echo "SMTP_PASSWORD=Alt-Pw" >> "$A"
run_setup --answers-file "$A" --env-file "$W/.env" >/dev/null
printf 'tt_smtp_password_' > "$ST/bad_smtp_prefix"   # the backend does not start with any rotated SMTP secret
(cd "$W" && ./settings.sh --env-file "$W/.env" secret-rotate smtp --value-file <(printf 'Neu-Pw')) >"$ROOT/out" 2>&1; rc=$?
left="$(find "$ST/secrets" -name 'tt_smtp_password_*' | wc -l | tr -d ' ')"
[ "$rc" != 0 ] && has "$W/.env" "SECRET_SMTP_PASSWORD_NAME=tt_smtp_password" && [ "$left" = 0 ] && has "$ROOT/out" "ist entfernt"; ok "failed rotation: stack back on the old secret, the new one really removed, and the message says so" $?
# when the new secret cannot be removed, the message must not claim it was: the stub keeps every secret that is marked in use
new_case c13b; base_answers; echo "SMTP_HOST=smtp.example.test" >> "$A"; echo "SMTP_FROM=n@example.test" >> "$A"; echo "SMTP_PASSWORD=Alt-Pw" >> "$A"
run_setup --answers-file "$A" --env-file "$W/.env" >/dev/null
printf 'tt_smtp_password_' > "$ST/bad_smtp_prefix"; : > "$ST/inuse_all"
(cd "$W" && ./settings.sh --env-file "$W/.env" secret-rotate smtp --value-file <(printf 'Neu-Pw2')) >"$ROOT/out" 2>&1; rc=$?
[ "$rc" != 0 ] && [ "$(find "$ST/secrets" -name 'tt_smtp_password_*' | wc -l | tr -d ' ')" -ge 1 ] && has "$ROOT/out" "NOCH VORHANDEN" && has "$ROOT/out" "Docker meldet: Error: secret" && ! has "$ROOT/out" "ist entfernt" && ! has "$ROOT/out" "ein Dienst nutzt es noch"; ok "a left-over secret is reported as left over with Docker's message, never as removed" $?
# Swarm releases the secret a moment after the rollback: the removal is retried
new_case c13c; base_answers; echo "SMTP_HOST=smtp.example.test" >> "$A"; echo "SMTP_FROM=n@example.test" >> "$A"; echo "SMTP_PASSWORD=Alt-Pw" >> "$A"
run_setup --answers-file "$A" --env-file "$W/.env" >/dev/null
printf 'tt_smtp_password_' > "$ST/bad_smtp_prefix"; echo 1 > "$ST/rm_busy"
(cd "$W" && SETUP_SECRET_RM_WAIT=20 ./settings.sh --env-file "$W/.env" secret-rotate smtp --value-file <(printf 'Neu-Pw3')) >"$ROOT/out" 2>&1; rc=$?
[ "$rc" != 0 ] && [ "$(find "$ST/secrets" -name 'tt_smtp_password_*' | wc -l | tr -d ' ')" = 0 ] && has "$ROOT/out" "ist entfernt"; ok "the removal of the new secret is retried until Swarm lets go of it" $?
# Swarm rolls the failing update back itself and the old task is Running again: that is not a success
new_case c13d; base_answers; echo "SMTP_HOST=smtp.example.test" >> "$A"; echo "SMTP_FROM=n@example.test" >> "$A"; echo "SMTP_PASSWORD=Alt-Pw" >> "$A"
run_setup --answers-file "$A" --env-file "$W/.env" >/dev/null
printf 'tt_smtp_password_' > "$ST/bad_smtp_prefix"; : > "$ST/swarm_rollback"
(cd "$W" && ./settings.sh --env-file "$W/.env" secret-rotate smtp --value-file <(printf 'Neu-Pw4')) >"$ROOT/out" 2>&1; rc=$?
[ "$rc" != 0 ] && has "$ROOT/out" "zurückgerollt" && has "$W/.env" "SECRET_SMTP_PASSWORD_NAME=tt_smtp_password" && ! has "$ROOT/out" "Fertig"; ok "a Swarm-side rollback is detected: rotation fails, env reverted ($rc)" $?

# ---- 13e. N1: a finished older task listed before the running one must not make a running stack look stopped --------------------
new_case c16; base_answers; run_setup --answers-file "$A" --env-file "$W/.env" >/dev/null
: > "$ST/stale_task"; echo "DB_HOST=db.example.test" > "$A"
run_setup --answers-file "$A" --env-file "$W/.env" --dry-run; rc=$?
[ "$rc" = 0 ] && [ "$(grep -c 'vorhanden, unverändert' "$ROOT/out")" = 6 ] && hasnt "$ROOT/out" "läuft nicht" && hasnt "$ROOT/out" "neu eingeben" && hasnt "$ROOT/out" "wird als neues Secret"; ok "stale finished task first: dry run on the running stack asks for no password ($rc)" $?
run_setup --answers-file "$A" --env-file "$W/.env"; rc=$?
[ "$rc" = 0 ] && hasnt "$ROOT/out" "läuft nicht" && [ "$(ls "$ST/secrets" | wc -l | tr -d ' ')" = 6 ]; ok "stale finished task first: setup.sh on the running stack keeps all six secrets ($rc)" $?
# ---- 13f. N3: secrets in the long form like the Todolino template ---------------------------------------------------------------
[ "$(grep -c '^ *- source: tt_' "$SRC/stack.yaml")" -ge 6 ] && ! grep -q '^ *- tt_[a-z_]*$' "$SRC/stack.yaml"; ok "stack.yaml lists the secrets in the long form (source:)" $?

# ---- 14. layouts: deploy-branch clone, flat directory, development checkout ---------------------------------------------------
new_case c14; mkdir -p "$ROOT/c14/clone/deploy/swarm"; cp "$SRC"/*.sh "$SRC/stack.yaml" "$ROOT/c14/clone/deploy/swarm/"
base_answers
(cd "$ROOT/c14/clone/deploy/swarm" && ./setup.sh --non-interactive --yes --answers-file "$A") >"$ROOT/out" 2>&1; rc=$?
[ "$rc" = 0 ] && [ -f "$ROOT/c14/clone/.env" ] && [ ! -e "$ROOT/c14/clone/deploy/swarm/.env" ] && [ ! -e "$ROOT/c14/clone/deploy/swarm/stack.env" ]; ok "deploy-branch clone: setup writes .env in the root of the clone ($rc)" $?
(cd "$ROOT" && "$ROOT/c14/clone/deploy/swarm/settings.sh" show) >"$ROOT/out" 2>&1; rc=$?
[ "$rc" = 0 ] && has "$ROOT/out" "$ROOT/c14/clone/.env"; ok "settings.sh finds the root .env from any directory ($rc)" $?
new_case c14b; mkdir -p "$ROOT/c14b/dev/deploy/swarm"; : > "$ROOT/c14b/dev/Package.swift"; cp "$SRC"/*.sh "$SRC/stack.yaml" "$ROOT/c14b/dev/deploy/swarm/"
base_answers
(cd "$ROOT/c14b/dev/deploy/swarm" && ./setup.sh --non-interactive --yes --answers-file "$A") >"$ROOT/out" 2>&1; rc=$?
[ "$rc" = 0 ] && [ -f "$ROOT/c14b/dev/deploy/swarm/stack.env" ] && [ ! -e "$ROOT/c14b/dev/.env" ]; ok "development checkout: the root .env (Compose) is not touched, stack.env is used ($rc)" $?

# ---- 15. B7: the env inventory in docs/DEPLOYMENT.md names every variable the stack reads --------------------------------------
vars="$(grep -o '\${[A-Z][A-Z0-9_]*' "$SRC/stack.yaml" | sed 's/^\${//' | sort -u )"
missing=""; for v in $vars; do grep -q "\`$v\`" "$SRC/../../docs/DEPLOYMENT.md" || missing="$missing $v"; done
[ -z "$missing" ]; ok "every stack variable is classified in the inventory (missing:${missing:- none})" $?


# ---- deployment lock (deploy/swarm/lock.sh): one deploy at a time across all managers ----------------------------------------
LOCKNAME=timetrack_deployment-lock
foreign_lock() { mkdir -p "$ST/configs"; echo "cfg-$LOCKNAME|$(date +%s)|update.sh|other-manager|root|4242|sha-1111111|foreign" > "$ST/configs/$LOCKNAME"; }
new_case lk1; base_answers; run_setup --answers-file "$A" --env-file "$W/.env"; rc=$?
[ "$rc" = 0 ] && grep -q "docker config create .*timetrack.lock.tool=setup.sh.* $LOCKNAME -" "$ST/log" && [ ! -f "$ST/configs/$LOCKNAME" ]
ok "setup.sh takes the deployment lock and releases it ($rc)" $?
foreign_lock; : > "$ST/deploys.log"
(cd "$W" && ./settings.sh --env-file "$W/.env" apply) >"$ROOT/out" 2>&1; rc=$?
[ "$rc" != 0 ] && [ ! -s "$ST/deploys.log" ] && has "$ROOT/out" "Deploy-Sperre $LOCKNAME" && has "$ROOT/out" "other-manager" && [ -f "$ST/configs/$LOCKNAME" ]
ok "settings.sh apply refuses while another manager holds the lock ($rc)" $?
cp "$W/.env" "$ROOT/lk1.env"; before="$(ls "$ST/secrets")"
(cd "$W" && ./settings.sh --env-file "$W/.env" secret-rotate smtp --value-file <(printf 'Neu-Pw')) >"$ROOT/out" 2>&1; rc=$?
[ "$rc" != 0 ] && [ "$(ls "$ST/secrets")" = "$before" ] && cmp -s "$W/.env" "$ROOT/lk1.env" && has "$ROOT/out" "Deploy-Sperre"
ok "settings.sh secret-rotate with a held lock creates and changes nothing ($rc)" $?
new_case lk2; base_answers; foreign_lock
run_setup --answers-file "$A" --env-file "$W/.env"; rc=$?
[ "$rc" != 0 ] && [ -z "$(ls "$ST/secrets")" ] && [ ! -f "$W/.env" ] && has "$ROOT/out" "Deploy-Sperre"
ok "setup.sh with a held lock writes and creates nothing ($rc)" $?
new_case lk3; base_answers; : > "$ST/migrate_fail"; echo failed > "$ST/migrate_state"
run_setup --answers-file "$A" --env-file "$W/.env"; rc=$?
[ "$rc" != 0 ] && [ ! -f "$ST/configs/$LOCKNAME" ]; ok "a failed migration (task ended) releases the lock ($rc)" $?
new_case lk4; base_answers; : > "$ST/migrate_fail"; echo running > "$ST/migrate_state"
run_setup --answers-file "$A" --env-file "$W/.env"; rc=$?
[ "$rc" != 0 ] && [ -f "$ST/configs/$LOCKNAME" ] && has "$ROOT/out" "bleibt bestehen"; ok "an unfinished migration keeps the lock ($rc)" $?

# ---- pasted APNs key: hidden as one block (template secrets.sh: read_pem_input) ---------------------------------------------
cat > "$ROOT/ptyblock.py" <<'PY'
import os, pty, select, signal, sys, time
cwd, mode, value = sys.argv[1:4]
pid, fd = pty.fork()
if pid == 0:
    os.chdir(cwd); os.execv("./settings.sh", ["./settings.sh", "--env-file", ".env", "secret-rotate", "apns", "--no-apply"])
buf = b""; sent = False; done = False; deadline = time.time() + 90
while time.time() < deadline:
    r, _, _ = select.select([fd], [], [], 0.3)
    if r:
        try: d = os.read(fd, 4096)
        except OSError: done = True; break
        if not d: done = True; break
        buf += d
    if not sent and b"einf" in buf:
        time.sleep(0.5)
        if mode == "nonewline": os.write(fd, open(value).read().rstrip("\n").encode())
        else: os.write(fd, (value + "\n").encode())
        sent = True
if not done: os.kill(pid, signal.SIGKILL)
_, st = os.waitpid(pid, 0)
sys.stdout.write(buf.decode("utf-8", "replace")); sys.exit(os.waitstatus_to_exitcode(st) if done else 99)
PY
[ -f "$ROOT/apns.p8" ] || openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$ROOT/apns.p8" 2>/dev/null
rotated_apns() { local an; an="$(sed -n 's/^SECRET_APNS_KEY_NAME=//p' "$W/.env")"; [[ "$an" =~ _[0-9]{14}$ ]] && [ "$(cat "$ST/secrets/$an")" = "$(cat "$ROOT/apns.p8")" ]; }
new_case pem1; base_answers; run_setup --answers-file "$A" --env-file "$W/.env" >/dev/null
python3 "$ROOT/ptyblock.py" "$W" nonewline "$ROOT/apns.p8" >"$ROOT/out" 2>&1; rc=$?
[ "$rc" = 0 ] && rotated_apns; ok "a pasted key without a final line break is accepted ($rc)" $?
body="$(sed -n 2p "$ROOT/apns.p8")"
! grep -qF -- "${body:0:20}" "$ROOT/out"; ok "nothing of the pasted key body shows on the terminal" $?
new_case pem2; base_answers; run_setup --answers-file "$A" --env-file "$W/.env" >/dev/null
python3 "$ROOT/ptyblock.py" "$W" path "$ROOT/apns.p8" >"$ROOT/out" 2>&1; rc=$?
[ "$rc" = 0 ] && rotated_apns; ok "a typed file path still works ($rc)" $?
echo; echo "$((N - FAILS))/$N passed"; [ "$FAILS" = 0 ]
