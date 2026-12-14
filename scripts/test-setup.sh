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
  "secret inspect") [ -f "$ST/secrets/$3" ] && exit 0; echo "Error: no such secret: $3" >&2; exit 1 ;;
  "secret create")
    [ -f "$ST/secrets/$3" ] && { echo "Error: secret $3 already exists" >&2; exit 1; }
    if [ "$4" = "-" ]; then cat > "$ST/secrets/$3"; else cat "$4" > "$ST/secrets/$3"; fi
    echo "id-$3"; exit 0 ;;
  "secret rm")
    [ -f "$ST/inuse/$3" ] && { echo "Error: secret $3 is in use by service" >&2; exit 1; }
    rm -f "$ST/secrets/$3"; echo "$3"; exit 0 ;;
  "secret ls") ls "$ST/secrets"; exit 0 ;;
  "stack deploy")
    # Like Swarm: every referenced external secret must exist, else the deploy is refused.
    for v in SECRET_DB_PASSWORD_NAME:tt_db_password SECRET_STORAGE_KEY_NAME:tt_storage_secret_key SECRET_VAPID_KEY_NAME:tt_vapid_private_key \
             SECRET_SMTP_PASSWORD_NAME:tt_smtp_password SECRET_OIDC_CLIENT_SECRET_NAME:tt_oidc_client_secret SECRET_APNS_KEY_NAME:tt_apns_private_key; do
      vn="${v%%:*}"; n="${!vn-${v#*:}}"
      [ -f "$ST/secrets/$n" ] || { echo "secret not found: $n" >&2; exit 1; }
    done
    echo "image=${TIMETRACK_IMAGE:-} replicas=${BACKEND_REPLICAS:-} db=${SECRET_DB_PASSWORD_NAME:-tt_db_password} smtp=${SECRET_SMTP_PASSWORD_NAME:-tt_smtp_password} stack=${*: -1}" >> "$ST/deploys.log"
    echo "${TIMETRACK_IMAGE:-}" > "$ST/image"; echo "${BACKEND_REPLICAS:-1}" > "$ST/replicas"
    exit 0 ;;
  "service inspect")
    [ -f "$ST/image" ] || { echo "Error: no such service" >&2; exit 1; }
    case "$args" in *ContainerSpec.Image*) cat "$ST/image" ;; *Replicated.Replicas*) cat "$ST/replicas" ;; *) echo abc ;; esac
    exit 0 ;;
  "service ps")
    case "$3" in *_migrate) echo "Complete 1 second ago" ;; *) echo "Running 1 second ago" ;; esac
    exit 0 ;;
  "service ls") echo "x 1/1"; exit 0 ;;
esac
echo "stub docker: unhandled: $*" >&2; exit 1
STUB
chmod +x "$ROOT/bin/docker"
export PATH="$ROOT/bin:$PATH" SETUP_HEALTH_WAIT=0

ok() { N=$((N + 1)); if [ "$2" = 0 ]; then echo "ok $N - $1"; else echo "NOT OK $N - $1"; FAILS=$((FAILS + 1)); fi; }
has() { grep -qF -- "$2" "$1" 2>/dev/null; }
hasnt() { ! grep -qF -- "$2" "$1" 2>/dev/null; }
new_case() { # name -> sets ST, W (working copy of deploy/swarm), A (answers file)
  ST="$ROOT/$1/st"; W="$ROOT/$1/swarm"; mkdir -p "$ST/secrets" "$ST/inuse" "$W"; export ST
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
run_setup --answers-file "$A" --env-file "$W/stack.env"; rc=$?
ok "first run succeeds ($rc)" "$rc"; [ "$rc" = 0 ] || sed 's/^/    /' "$ROOT/out" | tail -15
[ -f "$W/stack.env" ]; ok "stack.env written" $?
[ "$(ls -l "$W/stack.env" | cut -c1-10)" = "-rw-------" ]; ok "stack.env has mode 600" $?
[ "$(cat "$ST/secrets/tt_db_password" 2>/dev/null)" = "Sup3r-Geheim-DB-Passwort" ]; ok "database password entered -> secret tt_db_password" $?
[ "$(printf '%s' "$(cat "$ST/secrets/tt_storage_secret_key")" | base64 -d | wc -c | tr -d ' ')" = 32 ]; ok "storage key generated (32 bytes base64)" $?
[ "$(wc -c < "$ST/secrets/tt_vapid_private_key" | tr -d ' ')" = 43 ]; ok "VAPID key generated (43 characters)" $?
[ "$(cat "$ST/secrets/tt_smtp_password")" = "Mail-Passwort-123" ]; ok "SMTP password entered -> real secret" $?
[ "$(cat "$ST/secrets/tt_oidc_client_secret")" = TIMETRACK_PLACEHOLDER_UNSET ]; ok "OIDC secret is a placeholder" $?
[ "$(cat "$ST/secrets/tt_apns_private_key")" = TIMETRACK_PLACEHOLDER_UNSET ]; ok "APNs secret is a placeholder" $?
hasnt "$W/stack.env" "Sup3r-Geheim" && hasnt "$W/stack.env" "Mail-Passwort"; ok "no secret value in stack.env" $?
hasnt "$ROOT/out" "Sup3r-Geheim" && hasnt "$ROOT/out" "Mail-Passwort"; ok "no secret value in the output" $?
hasnt "$ST/log" "Sup3r-Geheim" && hasnt "$ST/log" "Mail-Passwort" && hasnt "$ST/log" "$(cat "$ST/secrets/tt_vapid_private_key")"; ok "no secret value in any docker argument" $?
has "$W/stack.env" "PUBLIC_BASE_URL=https://timetrack.example.test" && has "$W/stack.env" "WEBAUTHN_RP_ID=timetrack.example.test" && has "$W/stack.env" "DB_HOST=db.example.test"; ok "public address and database host derived/written" $?
has "$W/stack.env" "SECRET_DB_PASSWORD_NAME=tt_db_password"; ok "secret names are written to stack.env" $?
[ "$(grep -c . "$ST/deploys.log")" = 2 ] && has "$ST/deploys.log" "replicas=0" && tail -n 1 "$ST/deploys.log" | grep -q "replicas=1"; ok "deploy: migrate first with 0 replicas, then the backend" $?

# ---- 2. idempotent re-run keeps every secret -------------------------------------------------------------------------------
cp "$ST/secrets/tt_storage_secret_key" "$ROOT/key.before"
run_setup --env-file "$W/stack.env"; rc=$?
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
(cd "$W" && ./setup.sh --non-interactive --yes) >"$ROOT/out" 2>&1; rc=$?
ok "legacy .env is migrated ($rc)" "$rc"; [ "$rc" = 0 ] || sed 's/^/    /' "$ROOT/out" | tail -15
has "$W/stack.env" "DB_HOST=db.old.example.test" && has "$W/stack.env" "WEBAUTHN_RP_ID=old.example.test" && has "$W/stack.env" "OIDC_CLIENT_ID=timetrack"; ok "legacy values carried over to stack.env" $?
has "$W/stack.env" "SECRET_OIDC_CLIENT_SECRET_NAME=tt_oidc_client_secret_2"; ok "renamed legacy secret name kept" $?
[ "$(cat "$ST/secrets/tt_db_password")" = old-tt_db_password ] && [ "$(grep -c 'docker secret create' "$ST/log")" = 0 ]; ok "existing secrets adopted, nothing re-created or overwritten" $?
[ ! -f "$W/.env" ] && [ -f "$W/.env.legacy" ]; ok "legacy .env moved to .env.legacy (no dead path)" $?
has "$ROOT/out" "stack.env"; ok "migration is announced" $?
has "$ST/deploys.log" "db=tt_db_password"; ok "deploy ran with the adopted names" $?

# ---- 4. a stale env file with a missing secret is repaired (placeholder for optional, error for required) ------------------
new_case c4; base_answers; run_setup --answers-file "$A" --env-file "$W/stack.env" --no-deploy; rc=$?
ok "--no-deploy creates secrets and env but no deploy ($rc)" "$rc"; [ ! -s "$ST/deploys.log" ] 2>/dev/null; ok "--no-deploy does not deploy" $?
new_case c4b; : > "$A"; echo "DB_HOST=db.example.test" >> "$A"; echo "PUBLIC_DOMAIN=timetrack.example.test" >> "$A"
run_setup --answers-file "$A" --env-file "$W/stack.env"; rc=$?
[ "$rc" != 0 ] && has "$ROOT/out" "DB_PASSWORD"; ok "non-interactive without a database password fails and names it" $?
[ -z "$(ls "$ST/secrets")" ]; ok "nothing is created when the required secret is missing" $?

# ---- 5. dry run touches nothing ---------------------------------------------------------------------------------------------
new_case c5; base_answers; run_setup --answers-file "$A" --env-file "$W/stack.env" --dry-run; rc=$?
[ "$rc" = 0 ] && [ ! -f "$W/stack.env" ] && [ -z "$(ls "$ST/secrets")" ]; ok "--dry-run writes and creates nothing ($rc)" $?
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
    os.chdir(cwd); os.execv("./setup.sh", ["./setup.sh", "--no-deploy", "--env-file", "stack.env"])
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
has "$W/stack.env" "DB_HOST=db.pty.example.test" && has "$W/stack.env" "WEBAUTHN_RP_ID=pty.example.test"; ok "typed answers are in stack.env" $?

# ---- 7. settings.sh: show and rotation --------------------------------------------------------------------------------------
new_case c7; base_answers; echo "SMTP_HOST=smtp.example.test" >> "$A"; echo "SMTP_FROM=n@example.test" >> "$A"; echo "SMTP_PASSWORD=Alt-Mail-Pw" >> "$A"
run_setup --answers-file "$A" --env-file "$W/stack.env" >/dev/null
st() { (cd "$W" && ./settings.sh --env-file "$W/stack.env" "$@") >"$ROOT/out" 2>&1; }
st show; rc=$?
ok "settings show works ($rc)" "$rc"; has "$ROOT/out" "tt_db_password" && hasnt "$ROOT/out" "Sup3r-Geheim"; ok "show lists secret names, never values" $?
st secret-rotate smtp --value-file <(printf 'Neu-Mail-Pw'); rc=$?
ok "rotate smtp succeeds ($rc)" "$rc"; [ "$rc" = 0 ] || sed 's/^/    /' "$ROOT/out" | tail -15
new_name="$(sed -n 's/^SECRET_SMTP_PASSWORD_NAME=//p' "$W/stack.env")"
[[ "$new_name" =~ ^tt_smtp_password_[0-9]{14}$ ]] && [ "$(cat "$ST/secrets/$new_name")" = "Neu-Mail-Pw" ]; ok "rotation creates a new timestamped secret and points stack.env at it ($new_name)" $?
[ ! -f "$ST/secrets/tt_smtp_password" ]; ok "the old secret is removed after the rollout" $?
tail -n 1 "$ST/deploys.log" | grep -q "smtp=$new_name" && tail -n 1 "$ST/deploys.log" | grep -q "replicas=1"; ok "apply re-deployed with the new name and the running replica count" $?
hasnt "$ST/log" "Neu-Mail-Pw"; ok "rotated value never in a docker argument" $?
touch "$ST/inuse/$new_name"
st secret-rotate smtp --value-file <(printf 'Dritt-Pw'); rc=$?
ok "rotation succeeds even if the old secret cannot be removed yet ($rc)" "$rc"; has "$ROOT/out" "nicht entfernt"; ok "a kept old secret is reported" $?
rm -f "$ST/inuse/$new_name"
st secret-rotate db --value-file <(printf 'Neues-DB-Pw'); rc=$?
ok "rotate db succeeds ($rc)" "$rc"; has "$ROOT/out" "ALTER USER" && hasnt "$ROOT/out" "Neues-DB-Pw"; ok "rotate db explains the database step without printing the value" $?
st secret-rotate storage; rc=$?
[ "$rc" != 0 ] && has "$ROOT/out" "--accept-data-loss"; ok "rotating the storage key is refused without --accept-data-loss" $?
old_vapid="$(cat "$ST/secrets/tt_vapid_private_key")"
st secret-rotate vapid --yes; rc=$?
vname="$(sed -n 's/^SECRET_VAPID_KEY_NAME=//p' "$W/stack.env")"
[ "$rc" = 0 ] && [ "$(wc -c < "$ST/secrets/$vname" | tr -d ' ')" = 43 ] && [ "$(cat "$ST/secrets/$vname")" != "$old_vapid" ]; ok "rotate vapid generates a new random key ($vname)" $?
st set PUBLISHED_PORT=19090; rc=$?
[ "$rc" = 0 ] && has "$W/stack.env" "PUBLISHED_PORT=19090"; ok "settings set writes a validated value ($rc)" $?
st set NO_SUCH_KEY=1; rc=$?
[ "$rc" != 0 ]; ok "settings set rejects an unknown key" $?
st set 'DB_HOST=bad value;rm'; rc=$?
[ "$rc" != 0 ]; ok "settings set rejects an unsafe value" $?

# ---- 8. update.sh finds stack.env (and still the legacy .env) ----------------------------------------------------------------
new_case c8; base_answers; run_setup --answers-file "$A" --env-file "$W/stack.env" >/dev/null
(cd "$W" && ./update.sh --status --no-self-check --dry-run) >"$ROOT/out" 2>&1
hasnt "$ROOT/out" "Keine .env gefunden"; ok "update.sh locates stack.env next to the script" $?
grep -q "create-secrets" "$SRC/update.sh" "$SRC/stack.yaml" 2>/dev/null && r=1 || r=0; ok "no reference to create-secrets.sh is left in update.sh/stack.yaml" $r
[ ! -e "$SRC/create-secrets.sh" ]; ok "create-secrets.sh is gone" $?

echo; echo "$((N - FAILS))/$N passed"; [ "$FAILS" = 0 ]
