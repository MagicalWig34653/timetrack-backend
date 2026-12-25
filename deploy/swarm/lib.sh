#!/usr/bin/env bash
# Shared helpers of setup.sh and settings.sh (sourced, never run on its own): output, env file handling, the Swarm secrets
# of the Timetrack stack, value generators, validators and the stack deploy. Code and comments are English, all output for
# the operator is German. Secret values only ever travel through stdin and files with mode 0600, never through arguments.

START_TIME="${START_TIME:-$(date +%s)}"
elapsed() { local t=$(( $(date +%s) - START_TIME )); printf '%02d:%02d' $((t / 60)) $((t % 60)); }
say() { printf '[%s] %s\n' "$(elapsed)" "$*"; }
warn() { printf '[%s] WARNUNG: %s\n' "$(elapsed)" "$*" >&2; }
die() { echo "[$(elapsed)] Fehler: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 wird benötigt, ist aber nicht installiert"; }

# ---------------------------------------------------------------- where the env file lives
# Deploy-branch clone: the file is `.env` in the root of the clone (the scripts live in deploy/swarm/); a flat directory: `.env`
# next to the scripts; a development checkout (Package.swift in the root, `.env` there is the Compose file): deploy/swarm/stack.env.
# `stack.env` next to the scripts is the name of the first version of these scripts and is still read (and moved to `.env`).
env_file_for() { # script_dir
  local d="$1" r
  case "$d" in
    */deploy/swarm)
      r="$(cd "$d/../.." && pwd)"
      if [ -f "$r/Package.swift" ]; then echo "$d/stack.env"; else echo "$r/.env"; fi ;;
    *) echo "$d/.env" ;;
  esac
}
legacy_env_for() { # script_dir env_file -> first existing older env file that is not the target; empty when none
  local c
  for c in "$1/stack.env" "$1/.env"; do
    [ -f "$c" ] && [ "$c" != "$2" ] && { echo "$c"; return 0; }
  done
  return 0
}
# Finds the env file of an existing installation (no --env-file): the current location, then the older ones, then the cwd.
find_env_file() { # script_dir
  local c
  for c in "$(env_file_for "$1")" "$1/stack.env" "$1/.env" ./.env ./stack.env; do
    [ -f "$c" ] && { echo "$c"; return 0; }
  done
  return 0
}
# Temporary files (a pasted APNs key) live in one private directory that is removed on exit.
TT_TMP=""
# Sets TT_FILE. Never call it in $(...): the parent shell would not learn of the directory and could not remove it.
tt_tmpfile() { [ -n "$TT_TMP" ] || TT_TMP="$(mktemp -d "${TMPDIR:-/tmp}/tt-deploy.XXXXXX")"; TT_FILE="$(mktemp "$TT_TMP/key.XXXXXX")"; }
tt_cleanup() {
  if [ "${LOCK_HELD:-0}" = 1 ]; then lock_finish || true; fi
  [ -z "$TT_TMP" ] || rm -rf "$TT_TMP"
}

# ---------------------------------------------------------------- deployment lock (shared with update.sh)
# shellcheck source=lock.sh
. "$(dirname "${BASH_SOURCE[0]}")/lock.sh"
# take_deploy_lock TOOL: one deploy at a time across all managers; tt_cleanup releases it. Expects STACK.
take_deploy_lock() {
  if ! lock_acquire "$1" ""; then
    if lock_read; then lock_report >&2; else die "Die Deploy-Sperre $(lock_name) ließ sich nicht anlegen: ${LOCK_ERR}"; fi
    exit 1
  fi
  LOCK_HELD=1
}

# ---------------------------------------------------------------- APNs key input
# shellcheck disable=SC2034 # KEY_FILE is read by setup.sh and settings.sh
# Reads the APNs key: the path of the .p8 file OR the pasted content. KEY_FILE = a file that holds the key.
# The terminal echo stays off for the WHOLE input (not just during one "read -s"), else lines that arrive between two reads
# show up in clear text. The pasted key ends with its -----END ...----- line (also without a final line break), a line END or
# one Ctrl-D. Read character by character (-icanon): line-wise a last line without break would hang.
# The EXIT trap restores the terminal; INT/TERM only exit, because an interrupted "read -n" writes its own state back first.
read_apns_key() {
  local c line="" text="" path="" tty=0 saved="" old_exit
  if [ -t 0 ]; then
    tty=1
    saved="$(stty -g 2>/dev/null)" || saved=""
    old_exit="$(trap -p EXIT)"
    eval "set -- $old_exit"   # $3 = the current EXIT command, it still runs after the terminal is restored
    # shellcheck disable=SC2064 # evaluated now on purpose: state and old command are fixed in the trap
    trap "stty '$saved' 2>/dev/null; ${3-}" EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP
    [ -z "$saved" ] || stty -echo -icanon min 1 time 0 2>/dev/null
  fi
  # The prompt is printed only after the echo is off: whoever pastes right away sees nothing.
  printf 'APNs-Schlüssel (.p8): Pfad der Datei ODER den Inhalt einfügen (Eingabe wird nicht angezeigt): '
  while IFS= read -r -n 1 -d '' c; do
    if [ "$c" = $'\n' ]; then
      line="${line%$'\r'}"
      if [ -z "$text" ]; then case "$line" in *-----BEGIN*) ;; *) path="$line"; line=""; break ;; esac; fi
      if [ "$line" = END ]; then line=""; break; fi
      text+="$line"$'\n'
      case "$line" in *-----END*-----) line=""; break ;; esac
      line=""
    elif [ "$tty" = 1 ] && [ "$c" = $'\004' ]; then break
    else
      line+="$c"
      if [ "$tty" = 1 ]; then case "$line" in *"-----END "*"KEY-----") break ;; esac; fi
    fi
  done
  echo
  [ -z "$line" ] || text+="${line%$'\r'}"$'\n'
  if [ "$tty" = 1 ]; then
    # Line breaks left in the input buffer must not answer the next prompt.
    while IFS= read -r -n 1 -d '' -t 1 c; do :; done
    [ -z "$saved" ] || stty "$saved" 2>/dev/null
    trap - INT TERM HUP EXIT
    [ -z "$old_exit" ] || eval "$old_exit"
  fi
  case "$text" in
    *-----BEGIN*) tt_tmpfile; printf '%s' "$text" > "$TT_FILE"; KEY_FILE="$TT_FILE" ;;
    *) [ -n "$path$text" ] || die "Eingabe abgebrochen"; KEY_FILE="${path:-${text%$'\n'}}" ;;
  esac
}

# Content of placeholder secrets. Must match scripts/docker-entrypoint.sh and EnvironmentSanitizer in the backend:
# an optional secret that holds this text counts as "not configured".
# shellcheck disable=SC2034 # used by setup.sh
PLACEHOLDER="TIMETRACK_PLACEHOLDER_UNSET"

# ---------------------------------------------------------------- secret kinds
# db: entered (required)   storage, vapid: generated   smtp, oidc, apns: entered (optional, placeholder until set)
# shellcheck disable=SC2034 # used by setup.sh and settings.sh
SECRET_KINDS="db storage vapid smtp oidc apns"
kind_default_name() {
  case "$1" in
    db) echo tt_db_password ;; storage) echo tt_storage_secret_key ;; vapid) echo tt_vapid_private_key ;;
    smtp) echo tt_smtp_password ;; oidc) echo tt_oidc_client_secret ;; apns) echo tt_apns_private_key ;;
    *) return 1 ;;
  esac
}
kind_env_var() { # the stack.yaml variable that names the Docker secret of a kind
  case "$1" in
    db) echo SECRET_DB_PASSWORD_NAME ;; storage) echo SECRET_STORAGE_KEY_NAME ;; vapid) echo SECRET_VAPID_KEY_NAME ;;
    smtp) echo SECRET_SMTP_PASSWORD_NAME ;; oidc) echo SECRET_OIDC_CLIENT_SECRET_NAME ;; apns) echo SECRET_APNS_KEY_NAME ;;
    *) return 1 ;;
  esac
}
kind_label() {
  case "$1" in
    db) echo "Datenbank-Passwort" ;; storage) echo "Speicher-Schlüssel (S3-Zugangsdaten)" ;; vapid) echo "VAPID-Schlüssel (Web-Push)" ;;
    smtp) echo "SMTP-Passwort" ;; oidc) echo "OIDC-Client-Secret" ;; apns) echo "APNs-Schlüssel (.p8)" ;;
    *) return 1 ;;
  esac
}
valid_kind() { case "$1" in db|storage|vapid|smtp|oidc|apns) return 0 ;; *) return 1 ;; esac; }

# ---------------------------------------------------------------- env file
# The env file holds NO secret values, only plain settings and the NAMES of the Docker secrets. Mode 0600, gitignored.
env_get() { # file key -> last value (surrounding quotes removed); empty when absent
  [ -f "$1" ] || return 0
  sed -n "s/^$2=//p" "$1" | tail -n 1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/"
}
env_has() { [ -f "$1" ] && grep -q "^$2=" "$1"; }
env_quote() { case "$1" in *[[:space:]]*) printf '"%s"' "$1" ;; *) printf '%s' "$1" ;; esac; }
env_set() { # file key value: replace the line (or append), atomically, mode 0600
  local file="$1" key="$2" value="$3" tmp line done=0
  tmp="$(mktemp "$(dirname "$file")/.stack.env.XXXXXX")" || die "temporäre Datei neben $file nicht anlegbar"
  chmod 600 "$tmp"
  if [ -f "$file" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        "$key="*) if [ "$done" = 0 ]; then printf '%s=%s\n' "$key" "$(env_quote "$value")" >> "$tmp"; done=1; fi ;;
        *) printf '%s\n' "$line" >> "$tmp" ;;
      esac
    done < "$file"
  fi
  [ "$done" = 1 ] || printf '%s=%s\n' "$key" "$(env_quote "$value")" >> "$tmp"
  mv "$tmp" "$file"
}
env_unset() { # file key: removes the line
  [ -f "$1" ] || return 0
  local tmp; tmp="$(mktemp "$(dirname "$1")/.stack.env.XXXXXX")"; chmod 600 "$tmp"
  grep -v "^$2=" "$1" > "$tmp" || true
  mv "$tmp" "$1"
}
kind_name() { # env_file kind -> the secret name the stack uses (env value, else the default name)
  local v; v="$(env_get "$1" "$(kind_env_var "$2")")"
  if [ -n "$v" ]; then printf '%s' "$v"; else kind_default_name "$2"; fi
}

# ---------------------------------------------------------------- validators (print a hint to stderr, return 1)
bad() { echo "  ungültig: $*" >&2; return 1; }
valid_stack() { [[ "$1" =~ ^[a-z][a-z0-9-]{0,40}$ ]] || bad "Stack-Name: Kleinbuchstaben, Ziffern, '-', beginnt mit einem Buchstaben"; }
valid_image() { [[ "$1" =~ ^[a-z0-9][A-Za-z0-9._/-]*(:[A-Za-z0-9_][A-Za-z0-9_.-]{0,127})?$ ]] || bad "Image wie ghcr.io/<owner>/timetrack-backend:latest"; }
valid_host() { [[ "$1" =~ ^[A-Za-z0-9_]([A-Za-z0-9_.-]*[A-Za-z0-9_])?$ ]] || bad "Hostname oder IP-Adresse"; }
valid_domain() { { valid_host "$1" 2>/dev/null && { [[ "$1" == *.* ]] || [ "$1" = localhost ]; } && [ "$1" = "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" ]; } || bad "Domain in Kleinbuchstaben, z. B. timetrack.example.org"; }
valid_origin() { [[ "$1" =~ ^https?://[a-z0-9.-]+(:[0-9]{1,5})?$ ]] || bad "Origin wie https://timetrack.example.org (ohne Pfad und ohne Schrägstrich am Ende)"; }
valid_port() { { [[ "$1" =~ ^[0-9]{1,5}$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; } || bad "Port 1-65535"; }
valid_count() { { [[ "$1" =~ ^[0-9]{1,2}$ ]]; } || bad "Zahl 0-99"; }
valid_int() { [[ "$1" =~ ^[0-9]{1,6}$ ]] || bad "ganze Zahl"; }
valid_bool() { [[ "$1" == true || "$1" == false ]] || bad "true oder false"; }
valid_tribool() { [[ -z "$1" || "$1" == true || "$1" == false ]] || bad "true, false oder leer (automatisch)"; }
valid_dbtls() { [[ "$1" == required || "$1" == off ]] || bad "required (Standard) oder off"; }
valid_smtptls() { [[ "$1" == starttls || "$1" == implicit || "$1" == off ]] || bad "starttls, implicit oder off"; }
valid_csp() { [[ "$1" == enforce || "$1" == report-only || "$1" == off ]] || bad "enforce, report-only oder off"; }
valid_ident() { [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}$ ]] || bad "Name aus Buchstaben, Ziffern, _ . -"; }
valid_nonempty() { [ -n "$1" ] || bad "darf nicht leer sein"; }
valid_cidrs() { [[ -z "$1" || "$1" =~ ^[0-9a-fA-F:./]+(,[0-9a-fA-F:./]+)*$ ]] || bad "Netze in CIDR-Schreibweise, kommagetrennt (z. B. 10.0.0.0/24)"; }
valid_appids() { [[ -z "$1" || "$1" =~ ^[A-Z0-9]{10}\.[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+(,[A-Z0-9]{10}\.[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+)*$ ]] || bad "<TeamID>.<BundleID>[,...] (Team-ID: 10 Zeichen A-Z0-9)"; }
valid_mailaddr() { [[ "$1" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || bad "Adresse wie noreply@example.org"; }
valid_subject() { [[ -z "$1" || "$1" =~ ^(mailto:[^[:space:]]+@[^[:space:]]+|https://[^[:space:]]+)$ ]] || bad "mailto:<adresse> oder https://<url>"; }
valid_url() { [[ -z "$1" || "$1" =~ ^https://[^[:space:]]+$ ]] || bad "https://-Adresse"; }
valid_keyid() { [[ -z "$1" || "$1" =~ ^[A-Z0-9]{10}$ ]] || bad "10 Zeichen A-Z0-9"; }
valid_bundles() { [[ -z "$1" || "$1" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+(,[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+)*$ ]] || bad "Bundle-IDs kommagetrennt (z. B. com.example.timetrack)"; }
# Values end up in a shell-sourced env file: no quotes, backslashes, dollar signs, back ticks, shell operators or line breaks.
valid_plain() {
  case "$1" in *[\"\'\\\$\`\;\&\|\<\>\(\)\!\#]*|*$'\n'*|*$'\r'*) bad "enthält Zeichen, die in der Env-Datei nicht erlaubt sind (Anführungszeichen, \\ \$ \` ; & | < > ( ) ! #)"; return 1 ;; esac
}
# Picks the validator of a stack.yaml variable.
validator_for() {
  case "$1" in
    TIMETRACK_IMAGE) echo valid_image ;;
    TIMETRACK_STACK) echo valid_stack ;;
    DB_HOST) echo valid_host ;;
    DB_PORT|PUBLISHED_PORT|SMTP_PORT) echo valid_port ;;
    DB_TLS) echo valid_dbtls ;;
    SMTP_TLS) echo valid_smtptls ;;
    PWA_CSP_MODE) echo valid_csp ;;
    BACKEND_REPLICAS|PINNED_REPLICAS) echo valid_count ;;
    NOTIFICATIONS_ENABLED|LOG_TIMESTAMPS) echo valid_bool ;;
    *_ENABLED) echo valid_tribool ;;
    PUBLIC_BASE_URL|WEBAUTHN_ORIGIN) echo valid_origin ;;
    WEBAUTHN_RP_ID) echo valid_domain ;;
    TRUSTED_PROXY_CIDRS) echo valid_cidrs ;;
    APPLE_APP_IDS) echo valid_appids ;;
    VAPID_SUBJECT) echo valid_subject ;;
    SMTP_FROM) echo valid_mailaddr ;;
    OIDC_ISSUER) echo valid_url ;;
    DB_POOL_*|SESSION_*|HSTS_*|MAINTENANCE_*|MCP_AUDIT_*|GROUPS_RETENTION_*|IMPORT_JOB_*|STORAGE_ORPHAN_*|DB_KEEPALIVE_*) echo valid_int ;;
    *) echo valid_plain ;;
  esac
}
# Every variable the stack file reads (plus the stack name): the allow-list of `settings.sh set`.
stack_variables() { # stack_file
  { grep -o '\${[A-Z][A-Z0-9_]*' "$1" | sed 's/^\${//'; echo TIMETRACK_STACK; } | sort -u
}

# ---------------------------------------------------------------- generators (print to stdout)
# 32 random bytes, base64: AES-256-GCM key for stored S3 credentials and the group link tokens.
gen_storage_key() { openssl rand -base64 32 | tr -d '\n'; }
# P-256 private key, 32 bytes, base64url without padding (Web Push). SEC1 DER: 7 bytes header, then the private scalar.
gen_vapid_key() {
  openssl ecparam -name prime256v1 -genkey -noout 2>/dev/null | openssl ec -outform DER 2>/dev/null \
    | tail -c +8 | head -c 32 | base64 | tr '+/' '-_' | tr -d '=\n'
}
gen_kind_value() { # storage|vapid -> value; dies when the generator output is not what the backend expects
  local v
  case "$1" in
    storage) v="$(gen_storage_key)"; [ "$(printf '%s' "$v" | base64 -d 2>/dev/null | wc -c | tr -d ' ')" = 32 ] || die "Erzeugen des Speicher-Schlüssels fehlgeschlagen" ;;
    vapid) v="$(gen_vapid_key)"; [ "${#v}" -eq 43 ] || die "Erzeugen des VAPID-Schlüssels fehlgeschlagen (openssl-Ausgabe unerwartet, ${#v} Zeichen)" ;;
    *) die "für '$1' gibt es keinen Zufallswert" ;;
  esac
  printf '%s' "$v"
}
# The Apple .p8 key: unencrypted PEM, EC P-256. Checked without printing anything of it.
valid_p8() {
  [ -n "$1" ] && [ -r "$1" ] || { bad "lesbare .p8-Datei angeben"; return 1; }
  grep -q -e '-----BEGIN [A-Z ]*PRIVATE KEY-----' "$1" || { bad "kein PEM-Schlüssel (erwartet: die .p8-Datei von Apple)"; return 1; }
  ! grep -q 'BEGIN ENCRYPTED PRIVATE KEY' "$1" || { bad "der Schlüssel ist verschlüsselt (APNs-.p8-Dateien sind es nicht)"; return 1; }
  openssl pkey -in "$1" -noout -text </dev/null 2>/dev/null | grep -q 'prime256v1' || { bad "kein EC-P-256-Schlüssel (prime256v1)"; return 1; }
}

# ---------------------------------------------------------------- Swarm
secret_exists() { docker secret inspect "$1" >/dev/null 2>&1; }
secret_create() { # name  (value on stdin)
  local err
  err="$(docker secret create "$1" - 2>&1 >/dev/null)" || die "docker secret create '$1' schlug fehl (${err%%$'\n'*})"
}
service_exists() { docker service inspect "$1" >/dev/null 2>&1; }
svc_field() { docker service inspect --format "$2" "$1" 2>/dev/null; }

# Deploys the stack file with the environment of the env file; IMAGE and REPLICAS override the file (so a settings change never
# rolls the backend to another image). Extra Compose files: STACK_OVERRIDE_FILES (space separated).
deploy_stack() { # env_file stack_file stack image replicas
  local env_file="$1" stack_file="$2" stack="$3" image="$4" replicas="$5" extra=() f
  for f in ${STACK_OVERRIDE_FILES:-}; do [ -f "$f" ] || die "Overlay-Datei nicht gefunden: $f"; extra+=(-c "$f"); done
  # shellcheck disable=SC1090
  ( set +u; set -a; . "$env_file"; set +a
    [ -z "$image" ] || export TIMETRACK_IMAGE="$image"
    [ -z "$replicas" ] || export BACKEND_REPLICAS="$replicas"
    docker stack deploy --with-registry-auth -c "$stack_file" ${extra[@]+"${extra[@]}"} "$stack" ) >/dev/null 2>"${TMPDIR:-/tmp}/.tt-deploy-err.$$" \
    || { local e; e="$(head -n 1 "${TMPDIR:-/tmp}/.tt-deploy-err.$$" 2>/dev/null | cut -c1-200)"; rm -f "${TMPDIR:-/tmp}/.tt-deploy-err.$$"
         die "docker stack deploy ist fehlgeschlagen (${e:-keine Meldung}). Pflichtvariablen, Secrets (docker secret ls) und Overlays prüfen."; }
  rm -f "${TMPDIR:-/tmp}/.tt-deploy-err.$$"
}
# State word of the newest task of a service. `docker service ps` lists a finished older task BEFORE the running one, so the
# backend is asked for the newest task that is meant to run (mode "running"); a job (migration) takes the first line (mode "any").
task_state() { # service [running|any]
  docker service ps "$1" --no-trunc --format '{{.DesiredState}}|{{.CurrentState}}' 2>/dev/null \
    | awk -F'|' -v m="${2:-any}" 'm=="running" && $1!="Running" {next} {split($2,a," "); print a[1]; exit}'
}
# Waits until the newest task of a service reports a state starting with $2 (Complete|Running); says every 30 s what it waits for.
wait_state() { # service state timeout
  local svc="$1" want="$2" limit="${3:-180}" start=$SECONDS st mode=any next=30
  [ "$want" = Running ] && mode=running
  while [ $((SECONDS - start)) -lt "$limit" ]; do
    st="$(task_state "$svc" "$mode")"
    case "$st" in
      "$want"*) return 0 ;;
      Failed*|Rejected*|Orphaned*) [ "$want" = Complete ] && { echo "$svc: $st" >&2; return 2; } ;;
    esac
    if [ $((SECONDS - start)) -ge "$next" ]; then
      say "... '$svc' ist noch nicht $want (Zustand: ${st:-keine Aufgabe}, $((SECONDS - start)) s von $limit s)"; next=$((next + 30))
    fi
    sleep 2
  done
  echo "$svc: Zeitüberschreitung nach ${limit}s (letzter Zustand: ${st:-unbekannt})" >&2
  return 1
}
# When the service was updated by the deploy just made, waits until Swarm finishes that update. Swarm rolls a failing update back by
# itself (failure_action: rollback) and the old tasks then run again: "Running" alone would hide that. Returns 3 on a rollback.
# $2 is UpdateStatus.StartedAt from BEFORE the deploy: an unchanged value means no update took place (a stale status is ignored).
wait_update() { # service started_before timeout
  local svc="$1" before="$2" limit="${3:-240}" start=$SECONDS st state started next=30
  while :; do
    st="$(svc_field "$svc" '{{if .UpdateStatus}}{{.UpdateStatus.State}}|{{.UpdateStatus.StartedAt}}{{end}}')"
    state="${st%%|*}"; started="${st#*|}"
    { [ -z "$st" ] || [ "$started" = "$before" ]; } && return 0
    case "$state" in
      completed) return 0 ;;
      rollback_started|rollback_completed|paused) return 3 ;;
    esac
    [ $((SECONDS - start)) -lt "$limit" ] || return 1
    if [ $((SECONDS - start)) -ge "$next" ]; then say "... Swarm aktualisiert '$svc' noch (Zustand: ${state:-unbekannt}, $((SECONDS - start)) s von $limit s)"; next=$((next + 30)); fi
    sleep 2
  done
}

# ---------------------------------------------------------------- rollout (shared by setup.sh and settings.sh apply)
newest_task() { docker service ps "$1" -q 2>/dev/null | head -n 1; }
# true when the backend runs (>= 1 replica, newest task Running) and the newest migration job is Complete
stack_ok() { # stack
  local rep
  service_exists "${1}_backend" || return 1
  rep="$(svc_field "${1}_backend" '{{.Spec.Mode.Replicated.Replicas}}')"
  [ "${rep:-0}" -ge 1 ] 2>/dev/null || return 1
  [ "$(task_state "${1}_backend" running)" = Running ] && [ "$(task_state "${1}_migrate")" = Complete ]
}
# Removes a secret; Swarm refuses while a task that used it is still shutting down, so it is retried for up to $2 seconds.
# On failure SECRET_RM_ERR holds the last message of Docker.
secret_rm_wait() { # name seconds
  local deadline=$((SECONDS + ${2:-0}))
  SECRET_RM_ERR=""
  while :; do
    SECRET_RM_ERR="$(docker secret rm "$1" 2>&1 >/dev/null)" && { SECRET_RM_ERR=""; return 0; }
    SECRET_RM_ERR="$(printf '%s' "$SECRET_RM_ERR" | head -n 1 | cut -c1-160)"
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 3
  done
}
# One line for the operator: why the migration job could not finish (read from its log).
migrate_hint() { # service
  local log; log="$(docker service logs --tail 2000 "$1" 2>&1 | tr '[:upper:]' '[:lower:]')"
  case "$log" in
    *"access denied"*|*"authentication"*|*1045*) echo "Die Datenbank lehnt Benutzer oder Passwort ab. Passwort und Benutzer in der MariaDB prüfen, dann setup.sh erneut ausführen: es fragt das Passwort neu ab." ;;
    *certificate*|*"tls"*|*"ssl"*) echo "Die Datenbank-Verbindung scheitert an TLS (Zertifikat). Ist die MariaDB ohne TLS erreichbar, setup.sh erneut ausführen und bei der Datenbank-TLS-Frage 'off' wählen (Standard); mit 'required' muss der Name in DB_HOST zum Serverzertifikat passen." ;;
    *"unknown database"*|*1049*) echo "Die Datenbank existiert nicht: DB_NAME prüfen und die Datenbank in der MariaDB anlegen." ;;
    *"connection refused"*|*"can't connect"*|*"timed out"*|*"timeout"*|*"no such host"*|*"unknown host"*|*"name or service"*) echo "Die Datenbank ist nicht erreichbar: DB_HOST und DB_PORT prüfen (von jedem Swarm-Knoten aus erreichbar?)." ;;
    *) echo "Ursache im Log des Migrationsjobs: docker service logs $1" ;;
  esac
}
# After a deploy: wait until the migration job has run again (or force one) and finished. Dies with the cause when it fails.
wait_migration() { # stack previous_task_id
  local m="${1}_migrate" prev="$2" rc=0
  if [ -n "$prev" ]; then
    for _ in 1 2 3 4 5 6 7 8 9 10; do [ "$(newest_task "$m")" != "$prev" ] && break; sleep 1; done
    if [ "$(newest_task "$m")" = "$prev" ]; then
      docker service update --force --quiet "$m" >/dev/null 2>&1 || true
      for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do [ "$(newest_task "$m")" != "$prev" ] && break; sleep 1; done
    fi
  fi
  wait_state "$m" Complete "${SETUP_MIGRATE_WAIT:-300}" || rc=$?
  [ "$rc" = 0 ] || die "Migrationsjob nicht abgeschlossen. $(migrate_hint "$m")"
}
# Brings the stack up with the env file. A running backend keeps its image and replica count (a version change is update.sh's
# job). A backend with 0 replicas (first run, or a failed first run) starts the cold way: migration first, then the replicas.
rollout_stack() { # env_file stack_file stack
  local envf="$1" sf="$2" s="$3" rep="" image="" want prev="" started=""
  want="$(env_get "$envf" BACKEND_REPLICAS)"; want="${want:-1}"
  if service_exists "${s}_backend"; then
    rep="$(svc_field "${s}_backend" '{{.Spec.Mode.Replicated.Replicas}}')"
    image="$(svc_field "${s}_backend" '{{.Spec.TaskTemplate.ContainerSpec.Image}}')"
  fi
  if [ "${rep:-0}" -ge 1 ] 2>/dev/null; then
    say "Das laufende Backend-Image und die Replikazahl bleiben erhalten; ein Versionswechsel läuft über update.sh."
    started="$(svc_field "${s}_backend" '{{if .UpdateStatus}}{{.UpdateStatus.StartedAt}}{{end}}')"
    deploy_stack "$envf" "$sf" "$s" "$image" "$rep"
    wait_state "${s}_backend" Running "${SETUP_BACKEND_WAIT:-240}" || die "Das Backend meldet nicht 'Running' (docker service ps ${s}_backend; docker service logs ${s}_backend)."
    wait_update "${s}_backend" "$started" "${SETUP_BACKEND_WAIT:-240}" || {
      case $? in
        3) die "Swarm hat das Update des Backends zurückgerollt: die neue Konfiguration startet nicht (docker service logs ${s}_backend). Der alte Stand läuft weiter." ;;
        *) die "Das Update des Backends wurde nicht rechtzeitig abgeschlossen (docker service ps ${s}_backend)." ;;
      esac; }
    return 0
  fi
  service_exists "${s}_migrate" && prev="$(newest_task "${s}_migrate")"
  say "Deploy mit 0 Backend-Replikaten, die Migration läuft zuerst ..."
  deploy_stack "$envf" "$sf" "$s" "" 0
  wait_migration "$s" "$prev"
  if [ "$want" = 0 ]; then say "BACKEND_REPLICAS=0: das Backend bleibt aus."; return 0; fi
  say "Migration abgeschlossen, starte das Backend ($want Replikat(e)) ..."
  deploy_stack "$envf" "$sf" "$s" "" "$want"
  wait_state "${s}_backend" Running "${SETUP_BACKEND_WAIT:-240}" || die "Das Backend meldet nicht 'Running' (docker service ps ${s}_backend; docker service logs ${s}_backend)."
}
# GET /ready on the published port of this node; waits up to SETUP_HEALTH_WAIT seconds (default 60).
ready_check() { # port
  command -v curl >/dev/null 2>&1 || { warn "curl fehlt: /ready nicht geprüft"; return 0; }
  local deadline=$((SECONDS + ${SETUP_HEALTH_WAIT:-60}))
  while :; do
    curl -fsS --max-time 3 "http://127.0.0.1:${1}/ready" >/dev/null 2>&1 && return 0
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 3
  done
}
