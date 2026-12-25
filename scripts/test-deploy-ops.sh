#!/usr/bin/env bash
# Offline tests for the operator scripts on the source-free deploy branch: the branch is built by the real
# scripts/sync-deploy-branch.sh from the working tree (in a throw-away repository, nothing is pushed), and the MariaDB
# container mode of scripts/backup.sh runs against a stub `docker`. Usage: scripts/test-deploy-ops.sh
# shellcheck disable=SC2319  # "cmd; ok name $?" is the assertion idiom of this file
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
REPO="$PWD"
ROOT="$(mktemp -d)"; trap 'rm -rf "$ROOT"' EXIT
FAILS=0; N=0
ok() { N=$((N + 1)); if [ "$2" = 0 ]; then echo "ok $N - $1"; else echo "NOT OK $N - $1"; FAILS=$((FAILS + 1)); fi; }

# ---- 1. deploy branch: every script the shipped operation docs name is there and runs from the clone ------------------------
git init -q "$ROOT/src"
git ls-files -z --cached --others --exclude-standard | xargs -0 tar -cf - | tar -xf - -C "$ROOT/src"
(cd "$ROOT/src" && git add -A && git -c user.name=test -c user.email=test@example.invalid commit -qm snapshot && git branch -qM main \
  && GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid \
     scripts/sync-deploy-branch.sh >/dev/null) || { echo "building the deploy branch failed"; exit 1; }
git clone -q --branch deploy --single-branch "file://$ROOT/src" "$ROOT/deploy" || exit 1
for f in scripts/backup.sh scripts/restore.sh deploy/swarm/lock.sh deploy/swarm/setup.sh deploy/swarm/settings.sh deploy/swarm/update.sh; do
  [ -x "$ROOT/deploy/$f" ]; ok "deploy branch has $f (executable)" $?
done
(cd "$ROOT/deploy" && scripts/backup.sh --help && scripts/restore.sh --help && deploy/swarm/settings.sh --help && deploy/swarm/setup.sh --help) >"$ROOT/out" 2>&1
ok "backup, restore, settings and setup start from the clone (their libraries are there)" $?
[ ! -e "$ROOT/deploy/Package.swift" ] && [ ! -e "$ROOT/deploy/Sources" ] && [ ! -e "$ROOT/deploy/scripts/test-restore.sh" ]
ok "deploy branch carries no sources and no test scripts" $?

# ---- 2. backup in container mode: root password from the file variant, never as an argument ---------------------------------
mkdir -p "$ROOT/bin"
# `docker exec -i NAME sh -c ...` runs the inner command on this host with the "container environment" of the test.
cat > "$ROOT/bin/docker" <<'STUB'
#!/usr/bin/env bash
[ "$1 $2" = "exec -i" ] || exit 99
shift 3; exec "$@"
STUB
cat > "$ROOT/bin/mariadb" <<'STUB'
#!/usr/bin/env bash
echo "pwd=${MYSQL_PWD:-} args=$*"
STUB
chmod +x "$ROOT/bin/docker" "$ROOT/bin/mariadb"
client() { # env assignments... -> output of tt_mysql_q in container mode
  env -u MARIADB_ROOT_PASSWORD -u MARIADB_ROOT_PASSWORD_FILE "$@" PATH="$ROOT/bin:$PATH" \
    bash -c 'set -euo pipefail; . "$1/scripts/lib/backup-common.sh"; TT_DB_CONTAINER=db tt_mysql_q "SELECT 1"' x "$REPO" 2>&1
}
printf 'file-secret' > "$ROOT/pw"
out="$(client "MARIADB_ROOT_PASSWORD_FILE=$ROOT/pw")"
[[ "$out" == "pwd=file-secret "* ]] && [[ "${out#*args=}" != *file-secret* ]]; ok "container mode reads MARIADB_ROOT_PASSWORD_FILE, password not in the arguments" $?
out="$(client MARIADB_ROOT_PASSWORD=env-secret)"
[[ "$out" == "pwd=env-secret "* ]] && [[ "${out#*args=}" != *env-secret* ]]; ok "container mode with MARIADB_ROOT_PASSWORD, password not in the arguments" $?
out="$(client)"; rc=$?
[ "$rc" != 0 ] && [[ "$out" != *"args="* ]]; ok "container mode without any root password stops before the client runs" $?

# ---- 3. no leftovers and no readable dumps ---------------------------------------------------------------------------------
# A pasted APNs key lands in a temporary file that must be gone after the exit cleanup.
mkdir -p "$ROOT/keytmp"
printf -- '-----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----\n' \
  | TMPDIR="$ROOT/keytmp" bash -c 'set -euo pipefail; . "$1/deploy/swarm/lib.sh"; trap tt_cleanup EXIT; read_apns_key >/dev/null; [ -s "$KEY_FILE" ]' x "$REPO" >/dev/null 2>&1
ok "a pasted key is stored in a temporary file" $?
[ -z "$(find "$ROOT/keytmp" -mindepth 1)" ]; ok "the pasted key is removed on exit" $?

# A backup that fails half-way keeps its directory; nobody else may read what is in it.
printf '#!/usr/bin/env bash\necho "partial dump"\n' > "$ROOT/bin/mariadb-dump"; chmod +x "$ROOT/bin/mariadb-dump"
(umask 022; PATH="$ROOT/bin:$PATH" MARIADB_ROOT_PASSWORD=x scripts/backup.sh --driver mariadb --db-container db --db-name tt --out "$ROOT/bak") >"$ROOT/bak.log" 2>&1
[ $? != 0 ] && [ -n "$(find "$ROOT/bak" -name 'db.sql.gz')" ]; ok "an incomplete dump fails and is kept" $?
[ -z "$(find "$ROOT/bak" -mindepth 1 \( -perm -040 -o -perm -004 \))" ]; ok "the incomplete backup is private" $?

echo; echo "$((N - FAILS))/$N passed"; [ "$FAILS" = 0 ]
