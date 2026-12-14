#!/usr/bin/env bash
# Setup wizard for the Timetrack Docker Swarm stack: asks for (or reads) every setting INCLUDING all secrets, validates them,
# writes the env file (deploy/swarm/stack.env, mode 600, no secret values), creates the Docker secrets (typed or generated),
# deploys (migration job first, then the backend) and waits for it. Idempotent: existing secrets and values are kept.
#
# Usage: deploy/swarm/setup.sh [options]
#   --env-file FILE      env file to write and, when it exists, to read as defaults (default: deploy/swarm/stack.env)
#   --answers-file FILE  KEY=VALUE answers (same names as in the env file, plus the secret values DB_PASSWORD, SMTP_PASSWORD,
#                        OIDC_CLIENT_SECRET, APNS_KEY_SOURCE (path of the .p8 file) and optionally STORAGE_SECRET_KEY and
#                        VAPID_PRIVATE_KEY (else random); each secret value also as <KEY>_FILE = path). The file is parsed,
#                        never executed. PUBLIC_DOMAIN sets PUBLIC_BASE_URL, WEBAUTHN_RP_ID and WEBAUTHN_ORIGIN.
#   --non-interactive    never prompt; take answers (file, SETUP_<KEY> environment, existing env file, defaults)
#   --reconfigure        prompt again for every value, existing env values are the defaults
#   --stack NAME         stack name (default: timetrack)
#   --swarm-init         non-interactive: run `docker swarm init` when no swarm is active
#   --save-generated DIR write the generated storage and VAPID key to DIR (mode 0600) so they can go into a password manager
#   --no-deploy          write env file and create secrets only
#   --dry-run            no docker calls, no files, no secrets: shows the plan
#   --yes                do not ask for the final confirmation
# Migration: an existing legacy `.env` next to the env file and secrets with the old names (tt_*, also renamed ones through
# SECRET_*_NAME) are adopted: values are carried over, existing secrets are never touched, the old file becomes `.env.legacy`.
# Secret values are never written to the env file, never printed and never passed as docker arguments.
# TLS and the reverse proxy are external (docs/DEPLOYMENT.md).
# shellcheck disable=SC2034 # NAME_*, ACTION_*, V_* and the answer variables are read through indirect expansion (${!var})
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ENV_FILE="$SCRIPT_DIR/stack.env"
STACK_FILE="$SCRIPT_DIR/stack.yaml"
ANSWERS_FILE=""; NONINTERACTIVE=0; RECONFIGURE=0; STACK_ARG=""; SWARM_INIT=0; SAVE_DIR=""; NO_DEPLOY=0; DRY=0; YES=0

while [ $# -gt 0 ]; do
  case "$1" in
    --env-file) ENV_FILE="${2:?Wert für --env-file fehlt}"; shift 2 ;;
    --answers-file) ANSWERS_FILE="${2:?Wert für --answers-file fehlt}"; shift 2 ;;
    --non-interactive) NONINTERACTIVE=1; shift ;;
    --reconfigure) RECONFIGURE=1; shift ;;
    --stack) STACK_ARG="${2:?Wert für --stack fehlt}"; shift 2 ;;
    --swarm-init) SWARM_INIT=1; shift ;;
    --save-generated) SAVE_DIR="${2:?Wert für --save-generated fehlt}"; shift 2 ;;
    --no-deploy) NO_DEPLOY=1; shift ;;
    --dry-run) DRY=1; shift ;;
    --yes|-y) YES=1; shift ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unbekannte Option: $1 (siehe --help)" >&2; exit 64 ;;
  esac
done

# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"
STEP=0
step() { STEP=$((STEP + 1)); printf '\n[%s] == Schritt %d: %s\n' "$(elapsed)" "$STEP" "$*"; }
interactive() { [ "$NONINTERACTIVE" = 0 ] && [ -t 0 ]; }
if [ "$NONINTERACTIVE" = 0 ] && [ ! -t 0 ]; then die "keine Terminal-Eingabe: --non-interactive mit --answers-file verwenden"; fi
[ -f "$STACK_FILE" ] || die "Stack-Datei nicht gefunden: $STACK_FILE"
[ -z "$SAVE_DIR" ] || [ -d "$SAVE_DIR" ] || die "--save-generated: $SAVE_DIR ist kein Verzeichnis"

# ---------------------------------------------------------------- answer sources
# Parsed KEY=VALUE files (never sourced): answers go to A_<KEY>, the existing env file to E_<KEY>.
parse_kv() { # file prefix
  local file="$1" prefix="$2" line key val
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in *=*) ;; *) continue ;; esac
    key="${line%%=*}"; val="${line#*=}"
    [[ "$key" =~ ^[A-Z][A-Z0-9_]*$ ]] || continue
    case "$val" in \"*\") val="${val#\"}"; val="${val%\"}" ;; \'*\') val="${val#\'}"; val="${val%\'}" ;; esac
    printf -v "${prefix}${key}" '%s' "$val"
  done < "$file"
}
LEGACY_FILE=""
if [ ! -f "$ENV_FILE" ] && [ -f "$(dirname "$ENV_FILE")/.env" ]; then LEGACY_FILE="$(dirname "$ENV_FILE")/.env"; fi
HAVE_ENV=0
if [ -f "$ENV_FILE" ]; then HAVE_ENV=1; parse_kv "$ENV_FILE" E_
elif [ -n "$LEGACY_FILE" ]; then HAVE_ENV=1; parse_kv "$LEGACY_FILE" E_; fi
if [ -n "$ANSWERS_FILE" ]; then
  [ -f "$ANSWERS_FILE" ] || die "Antwortdatei nicht gefunden: $ANSWERS_FILE"
  parse_kv "$ANSWERS_FILE" A_
fi
REUSE=0
if [ "$HAVE_ENV" = 1 ] && [ "$RECONFIGURE" = 0 ]; then REUSE=1; fi

# Value precedence: answers file > SETUP_<KEY> environment > existing env file > default.
SRC=default; LV=""
lookup() { # key default -> LV, SRC
  local k="$1" d="$2" v
  v="A_$k"; if [ -n "${!v+x}" ]; then SRC=answer; LV="${!v}"; return 0; fi
  v="SETUP_$k"; if [ -n "${!v+x}" ]; then SRC="env"; LV="${!v}"; return 0; fi
  v="E_$k"; if [ -n "${!v+x}" ]; then SRC=existing; LV="${!v}"; return 0; fi
  SRC=default; LV="$d"
}
get() { lookup "$@"; printf '%s' "$LV"; }
ask() { # VAR "prompt" default validator [explanation]  (the answer lands in the variable VAR)
  local var="$1" prompt="$2" def="$3" validator="$4" help="${5:-}" cur val src
  lookup "$var" "$def"; cur="$LV"; src="$SRC"
  if [ "$NONINTERACTIVE" = 1 ] || { [ "$REUSE" = 1 ] && [ "$src" != default ]; } || [ "$src" = answer ] || [ "$src" = env ]; then
    if "$validator" "$cur" 2>/dev/null && valid_plain "$cur" 2>/dev/null; then printf -v "$var" '%s' "$cur"; return 0; fi
    if [ "$NONINTERACTIVE" = 1 ] || [ "$src" = answer ] || [ "$src" = env ]; then
      "$validator" "$cur" || valid_plain "$cur" || true
      die "ungültiger oder fehlender Wert für $var ('$cur', Quelle: $src)"
    fi
  fi
  [ -z "$help" ] || printf '\n%s\n' "$help"
  while :; do
    printf '%s [%s]: ' "$prompt" "$cur"
    IFS= read -r val || die "Eingabe abgebrochen"
    val="${val:-$cur}"
    if "$validator" "$val" && valid_plain "$val"; then printf -v "$var" '%s' "$val"; return 0; fi
  done
}
confirm() { # prompt default(y|n)
  local prompt="$1" def="$2" a hint='[j/N]'
  [ "$def" = y ] && hint='[J/n]'
  if ! interactive; then [ "$def" = y ]; return; fi
  printf '%s %s ' "$prompt" "$hint"
  IFS= read -r a || die "Eingabe abgebrochen"
  a="${a:-$def}"
  case "$a" in y|Y|j|J|ja|Ja|yes) return 0 ;; *) return 1 ;; esac
}
# A secret value given through the answers: <KEY> or <KEY>_FILE (path); empty when none.
provided_secret() {
  local key="$1" v f
  f="$(get "${key}_FILE" '')"; if [ -n "$f" ]; then [ -r "$f" ] || die "${key}_FILE nicht lesbar: $f"; tr -d '\r\n' < "$f"; return; fi
  v="A_$key"; if [ -n "${!v-}" ]; then printf '%s' "${!v}"; return; fi
  v="SETUP_$key"; if [ -n "${!v-}" ]; then printf '%s' "${!v}"; return; fi
}
# prompt_secret KEY label required(0|1) -> SECRET_VALUE (hidden input twice; empty only when not required)
prompt_secret() {
  local key="$1" label="$2" required="$3" a b
  SECRET_VALUE="$(provided_secret "$key")"
  [ -z "$SECRET_VALUE" ] || return 0
  [ "$NONINTERACTIVE" = 0 ] || return 0
  while :; do
    printf '%s (Eingabe wird nicht angezeigt%s): ' "$label" "$([ "$required" = 1 ] || echo ', leer = nicht verwenden')"
    IFS= read -rs a || die "Eingabe abgebrochen"; echo
    if [ -z "$a" ]; then [ "$required" = 1 ] || return 0; echo "  darf nicht leer sein" >&2; continue; fi
    printf '%s (Wiederholung): ' "$label"; IFS= read -rs b || die "Eingabe abgebrochen"; echo
    [ "$a" = "$b" ] && { SECRET_VALUE="$a"; return 0; }
    echo "  Eingaben stimmen nicht überein" >&2
  done
}

# ---------------------------------------------------------------- Step 1: preflight
step "Voraussetzungen prüfen"
need openssl
if [ "$DRY" = 1 ]; then
  say "Trockenlauf: keine Docker-Aufrufe, keine Dateien, keine Secrets."
else
  need docker
  docker info >/dev/null 2>&1 || die "Docker-Daemon nicht erreichbar (docker info schlägt fehl)"
  case "$(docker info --format '{{.Swarm.LocalNodeState}}')" in
    active)
      [ "$(docker info --format '{{.Swarm.ControlAvailable}}')" = true ] || die "dieser Knoten ist ein Swarm-Worker; das Skript muss auf einem Manager laufen"
      say "Swarm aktiv, dieser Knoten ist Manager." ;;
    inactive)
      if [ "$NONINTERACTIVE" = 1 ]; then [ "$SWARM_INIT" = 1 ] || die "kein aktiver Swarm; mit --swarm-init erlauben oder 'docker swarm init' ausführen"
      else confirm "Docker Swarm ist nicht aktiv. 'docker swarm init' jetzt ausführen?" n || die "ohne Swarm kein Stack-Deploy; abgebrochen"; fi
      docker swarm init >/dev/null; say "Swarm initialisiert." ;;
    *) die "Swarm-Status wird nicht unterstützt (erwartet: active oder inactive)" ;;
  esac
fi
if [ -n "$LEGACY_FILE" ]; then
  warn "Alte Konfiguration $LEGACY_FILE gefunden: die Werte werden nach $ENV_FILE übernommen, die alte Datei wird zu .env.legacy."
fi

# ---------------------------------------------------------------- Step 2: stack, image, database
step "Stack, Image und Datenbank"
ask TIMETRACK_STACK "Stack-Name" "${STACK_ARG:-timetrack}" valid_stack "Der Stack-Name bestimmt die Namen der Dienste (<name>_backend, <name>_migrate)."
[ -z "$STACK_ARG" ] || TIMETRACK_STACK="$STACK_ARG"
ask TIMETRACK_IMAGE "Image" "ghcr.io/magicalwig34653/timetrack-backend:latest" valid_image \
  "Für Produktion ein festes Tag wählen (z. B. :sha-<commit>); :latest folgt dem neuesten Entwicklungsstand."
ask DB_HOST "Datenbank-Host" "" valid_nonempty "Die MariaDB liegt außerhalb dieses Stacks. Mit DB_TLS=required muss der Name zum Serverzertifikat passen."
valid_host "$DB_HOST" || die "ungültiger Datenbank-Host"
ask DB_PORT "Datenbank-Port" "3306" valid_port
ask DB_NAME "Datenbank-Name" "timetrack" valid_ident
ask DB_USER "Datenbank-Benutzer" "timetrack" valid_ident
ask DB_TLS "Datenbank-TLS (required/off)" "required" valid_dbtls

# ---------------------------------------------------------------- Step 3: public address, proxy
step "Öffentliche Adresse, Passkeys und Reverse Proxy"
dom_default="$(get PUBLIC_DOMAIN '')"
[ -n "$dom_default" ] || dom_default="$(get WEBAUTHN_RP_ID 'timetrack.example.test')"
ask PUBLIC_DOMAIN "Öffentliche Domain" "$dom_default" valid_domain "Unter dieser Domain erreichen Browser und Apps das Backend (TLS und Reverse Proxy liegen außerhalb)."
ask WEBAUTHN_RP_ID "WebAuthn RP_ID (nackte Domain)" "$PUBLIC_DOMAIN" valid_domain \
  "Die RP_ID bindet die Passkeys an die Domain und kann später nicht ohne Verlust aller Passkeys geändert werden."
ask WEBAUTHN_ORIGIN "WebAuthn-Origin (genau wie im Browser)" "https://$PUBLIC_DOMAIN" valid_origin
PUBLIC_BASE_URL="$WEBAUTHN_ORIGIN"
lookup PUBLIC_BASE_URL ''; { [ "$SRC" = answer ] || [ "$SRC" = env ]; } && [ -n "$LV" ] && PUBLIC_BASE_URL="$LV"
valid_origin "$PUBLIC_BASE_URL" || die "PUBLIC_BASE_URL ungültig"
case "$WEBAUTHN_ORIGIN" in http://*) warn "Origin ohne https: Passkeys und sichere Cookies funktionieren nur auf localhost ohne TLS." ;; esac
ask TRUSTED_PROXY_CIDRS "Trusted-Proxy-Netze (CIDR, kommagetrennt)" "" valid_cidrs \
  "Hinter dem Routing-Mesh ist das das ingress-Netz: docker network inspect ingress. Den veröffentlichten Port per Firewall auf den Proxy beschränken!"
[ -n "$TRUSTED_PROXY_CIDRS" ] || warn "ohne Trusted-Proxy-Netze teilen sich alle Clients hinter dem Proxy ein Rate-Limit (docs/DEPLOYMENT.md, Abschnitt 9)."
ask PUBLISHED_PORT "Veröffentlichter TCP-Port (auf jedem Swarm-Knoten)" "18080" valid_port
ask APPLE_APP_IDS "Apple-App-IDs <TeamID>.<BundleID>, kommagetrennt (leer = aus)" "" valid_appids \
  "Für Passkeys in den nativen Apps. Leer: /.well-known/apple-app-site-association antwortet 404."
ask VAPID_SUBJECT "Web-Push-Kontakt (mailto:/https:, leer = Web-Push aus)" "" valid_subject

# ---------------------------------------------------------------- Step 4: optional features
step "Optionale Funktionen (E-Mail, OpenID Connect, APNs)"
# block_enabled KEY...: on when one of the keys is already set (answers, existing env), else asked on the terminal.
block_wanted() { # label key
  local cur; cur="$(get "$2" '')"
  if [ -n "$cur" ]; then return 0; fi
  [ "$NONINTERACTIVE" = 0 ] && [ "$REUSE" = 0 ] && confirm "$1 einrichten?" n
}
SMTP_ON=0; OIDC_ON=0; APNS_ON=0
if block_wanted "E-Mail-Versand (SMTP, Wiederherstellungscodes)" SMTP_HOST; then
  SMTP_ON=1
  ask SMTP_HOST "SMTP-Host" "" valid_host
  ask SMTP_PORT "SMTP-Port" "587" valid_port
  ask SMTP_TLS "SMTP-Sicherung (starttls/implicit)" "starttls" valid_smtptls
  ask SMTP_FROM "Absenderadresse" "" valid_mailaddr
  ask SMTP_FROM_NAME "Absendername" "Timetrack" valid_plain
  ask SMTP_USER "SMTP-Benutzer (leer = ohne Anmeldung)" "" valid_plain
fi
if block_wanted "OpenID-Connect-Anmeldung" OIDC_ISSUER; then
  OIDC_ON=1
  ask OIDC_ISSUER "OIDC-Issuer-URL" "" valid_url
  ask OIDC_CLIENT_ID "OIDC-Client-ID" "" valid_nonempty
  ask OIDC_NAME "Anzeigename der Anmeldung" "OpenID Connect" valid_plain
  ask OIDC_SCOPES "OIDC-Scopes" "openid email profile" valid_plain
fi
if block_wanted "APNs-Push für die Apple-Apps" APNS_KEY_ID; then
  APNS_ON=1
  ask APNS_KEY_ID "APNs-Key-ID" "" valid_keyid
  ask APNS_TEAM_ID "Apple-Team-ID" "" valid_keyid
  ask APNS_BUNDLE_IDS "Bundle-IDs (kommagetrennt)" "" valid_bundles
fi
[ "$SMTP_ON" = 1 ] || SMTP_HOST=""
[ "$OIDC_ON" = 1 ] || OIDC_ISSUER=""
[ "$APNS_ON" = 1 ] || APNS_KEY_ID=""

# ---------------------------------------------------------------- Step 5: secrets (collect and check before anything is created)
step "Geheimnisse"
declare_value() { printf -v "V_$1" '%s' "$2"; }
value_of() { local v="V_$1"; printf '%s' "${!v-}"; }
ACTION_db=""; ACTION_storage=""; ACTION_vapid=""; ACTION_smtp=""; ACTION_oidc=""; ACTION_apns=""
APNS_P8=""
NAME_db=""; NAME_storage=""; NAME_vapid=""; NAME_smtp=""; NAME_oidc=""; NAME_apns=""
for kind in $SECRET_KINDS; do
  n="$(get "$(kind_env_var "$kind")" "$(kind_default_name "$kind")")"
  valid_ident "$n" || die "ungültiger Secret-Name für $kind: $n"
  printf -v "NAME_$kind" '%s' "$n"
done
for kind in $SECRET_KINDS; do
  name_var="NAME_$kind"; name="${!name_var}"
  if [ "$DRY" = 0 ] && secret_exists "$name"; then
    printf -v "ACTION_$kind" '%s' adopt
    say "$(kind_label "$kind"): Secret '$name' ist schon vorhanden und bleibt unverändert."
    continue
  fi
  case "$kind" in
    db)
      prompt_secret DB_PASSWORD "Datenbank-Passwort" 1
      [ -n "$SECRET_VALUE" ] || die "Datenbank-Passwort fehlt: DB_PASSWORD (oder DB_PASSWORD_FILE) in der Antwortdatei angeben. Es muss zum Datenbank-Benutzer '$DB_USER' passen."
      declare_value db "$SECRET_VALUE"; ACTION_db=create ;;
    storage|vapid)
      v="$(provided_secret "$([ "$kind" = storage ] && echo STORAGE_SECRET_KEY || echo VAPID_PRIVATE_KEY)")"
      if [ -n "$v" ]; then declare_value "$kind" "$v"; printf -v "ACTION_$kind" '%s' create; else declare_value "$kind" "$(gen_kind_value "$kind")"; printf -v "ACTION_$kind" '%s' generate; fi ;;
    smtp)
      v=""
      if [ "$SMTP_ON" = 1 ] && [ -n "${SMTP_USER:-}" ]; then prompt_secret SMTP_PASSWORD "SMTP-Passwort" 0; v="$SECRET_VALUE"
      else v="$(provided_secret SMTP_PASSWORD)"; fi
      if [ -n "$v" ]; then declare_value smtp "$v"; ACTION_smtp=create; else declare_value smtp "$PLACEHOLDER"; ACTION_smtp=placeholder; fi ;;
    oidc)
      v=""
      if [ "$OIDC_ON" = 1 ]; then prompt_secret OIDC_CLIENT_SECRET "OIDC-Client-Secret (nur bei vertraulichem Client)" 0; v="$SECRET_VALUE"
      else v="$(provided_secret OIDC_CLIENT_SECRET)"; fi
      if [ -n "$v" ]; then declare_value oidc "$v"; ACTION_oidc=create; else declare_value oidc "$PLACEHOLDER"; ACTION_oidc=placeholder; fi ;;
    apns)
      p="$(get APNS_KEY_SOURCE '')"
      if [ -z "$p" ] && [ "$APNS_ON" = 1 ] && [ "$NONINTERACTIVE" = 0 ]; then
        printf 'Pfad der APNs-Schlüsseldatei (.p8): '; IFS= read -r p || die "Eingabe abgebrochen"
      fi
      if [ -n "$p" ]; then valid_p8 "$p" || die "APNS_KEY_SOURCE ungültig"; APNS_P8="$p"; ACTION_apns=create
      else declare_value apns "$PLACEHOLDER"; ACTION_apns=placeholder; fi ;;
  esac
done
# Values that were given for a secret that already exists are ignored: say so.
for kind in db smtp oidc; do
  act_var="ACTION_$kind"; [ "${!act_var}" = adopt ] || continue
  case "$kind" in db) k=DB_PASSWORD ;; smtp) k=SMTP_PASSWORD ;; oidc) k=OIDC_CLIENT_SECRET ;; esac
  [ -z "$(provided_secret "$k")" ] || warn "$k wurde angegeben, das Secret existiert aber schon und bleibt unverändert. Zum Ersetzen: settings.sh secret-rotate $kind"
done

echo
echo "Zusammenfassung (Geheimnisse werden nicht angezeigt):"
printf '  Stack: %s   Image: %s\n  Datenbank: %s@%s:%s/%s (TLS: %s)\n  Öffentlich: %s   Port: %s\n' \
  "$TIMETRACK_STACK" "$TIMETRACK_IMAGE" "$DB_USER" "$DB_HOST" "$DB_PORT" "$DB_NAME" "$DB_TLS" "$WEBAUTHN_ORIGIN" "$PUBLISHED_PORT"
for kind in $SECRET_KINDS; do
  name_var="NAME_$kind"; act_var="ACTION_$kind"
  printf '  %-38s %-26s %s\n' "$(kind_label "$kind")" "${!name_var}" "$(case "${!act_var}" in adopt) echo 'vorhanden, unverändert' ;; create) echo 'wird angelegt (eingegeben)' ;; generate) echo 'wird angelegt (zufällig erzeugt)' ;; placeholder) echo 'Platzhalter (Funktion aus)' ;; *) echo 'Trockenlauf' ;; esac)"
done
if [ "$DRY" = 1 ]; then echo; say "Trockenlauf beendet: nichts geschrieben, nichts angelegt."; exit 0; fi
if [ "$YES" = 0 ] && interactive; then confirm "Anlegen und ausrollen?" y || die "abgebrochen"; fi

# ---------------------------------------------------------------- Step 6: write env file, create secrets
step "Env-Datei schreiben und Secrets anlegen"
if [ ! -f "$ENV_FILE" ]; then
  if [ -n "$LEGACY_FILE" ]; then cp "$LEGACY_FILE" "$ENV_FILE"; chmod 600 "$ENV_FILE"
  else
    printf '# Timetrack Swarm stack: written by deploy/swarm/setup.sh, changed with deploy/swarm/settings.sh. Mode 0600, not committed.\n# NO secret values here, only the NAMES of the Docker secrets. Reference: docs/installation/konfiguration.md\n' > "$ENV_FILE"
    chmod 600 "$ENV_FILE"
  fi
fi
chmod 600 "$ENV_FILE"
set_env() { env_set "$ENV_FILE" "$1" "$2"; }
set_env TIMETRACK_STACK "$TIMETRACK_STACK"; set_env TIMETRACK_IMAGE "$TIMETRACK_IMAGE"
set_env DB_HOST "$DB_HOST"; set_env DB_PORT "$DB_PORT"; set_env DB_NAME "$DB_NAME"; set_env DB_USER "$DB_USER"; set_env DB_TLS "$DB_TLS"
set_env PUBLIC_BASE_URL "$PUBLIC_BASE_URL"; set_env WEBAUTHN_RP_ID "$WEBAUTHN_RP_ID"; set_env WEBAUTHN_ORIGIN "$WEBAUTHN_ORIGIN"
set_env TRUSTED_PROXY_CIDRS "$TRUSTED_PROXY_CIDRS"; set_env PUBLISHED_PORT "$PUBLISHED_PORT"
[ -z "$APPLE_APP_IDS" ] || set_env APPLE_APP_IDS "$APPLE_APP_IDS"
[ -z "$VAPID_SUBJECT" ] || set_env VAPID_SUBJECT "$VAPID_SUBJECT"
if [ "$SMTP_ON" = 1 ]; then
  for k in SMTP_HOST SMTP_PORT SMTP_TLS SMTP_FROM SMTP_FROM_NAME SMTP_USER; do set_env "$k" "${!k}"; done
fi
if [ "$OIDC_ON" = 1 ]; then for k in OIDC_ISSUER OIDC_CLIENT_ID OIDC_NAME OIDC_SCOPES; do set_env "$k" "${!k}"; done; fi
if [ "$APNS_ON" = 1 ]; then for k in APNS_KEY_ID APNS_TEAM_ID APNS_BUNDLE_IDS; do set_env "$k" "${!k}"; done; fi
for kind in $SECRET_KINDS; do name_var="NAME_$kind"; set_env "$(kind_env_var "$kind")" "${!name_var}"; done
say "Env-Datei geschrieben: $ENV_FILE (Modus 600)."
if [ -n "$LEGACY_FILE" ]; then mv "$LEGACY_FILE" "$(dirname "$LEGACY_FILE")/.env.legacy"; say "Alte Datei umbenannt: $(dirname "$LEGACY_FILE")/.env.legacy (kann nach der Prüfung gelöscht werden)."; fi

for kind in $SECRET_KINDS; do
  act_var="ACTION_$kind"; name_var="NAME_$kind"; act="${!act_var}"; name="${!name_var}"
  case "$act" in
    adopt) ;;
    create|generate|placeholder)
      if [ "$kind" = apns ] && [ "$act" = create ]; then secret_create "$name" < "$APNS_P8"
      else value_of "$kind" | secret_create "$name"; fi
      say "Secret '$name' angelegt ($(case "$act" in create) echo eingegeben ;; generate) echo zufällig erzeugt ;; *) echo Platzhalter ;; esac))." ;;
  esac
done
if [ -n "$SAVE_DIR" ]; then
  for kind in storage vapid; do
    act_var="ACTION_$kind"; name_var="NAME_$kind"
    [ "${!act_var}" = generate ] || continue
    [ ! -e "$SAVE_DIR/${!name_var}" ] || die "$SAVE_DIR/${!name_var} existiert schon; nichts überschrieben"
    value_of "$kind" > "$SAVE_DIR/${!name_var}"; chmod 600 "$SAVE_DIR/${!name_var}"
    say "Erzeugter Schlüssel gesichert: $SAVE_DIR/${!name_var} (Modus 600): in den Passwortmanager legen und die Datei löschen."
  done
elif [ "$ACTION_storage" = generate ] || [ "$ACTION_vapid" = generate ]; then
  warn "Die erzeugten Schlüssel lassen sich aus Docker nicht mehr auslesen (Sicherung mit --save-generated). Geht der Speicher-Schlüssel verloren, sind gespeicherte S3-Zugangsdaten unlesbar (docs/BETRIEB.md, Abschnitt 1)."
fi

# ---------------------------------------------------------------- Step 7: deploy
if [ "$NO_DEPLOY" = 1 ]; then
  echo; say "Ohne Deploy beendet (--no-deploy). Ausrollen: settings.sh apply (laufender Stack) bzw. dieses Skript ohne --no-deploy."; exit 0
fi
STACK="$TIMETRACK_STACK"
if service_exists "${STACK}_backend"; then
  step "Stack läuft schon: Konfiguration übernehmen"
  run_image="$(svc_field "${STACK}_backend" '{{.Spec.TaskTemplate.ContainerSpec.Image}}')"
  run_replicas="$(svc_field "${STACK}_backend" '{{.Spec.Mode.Replicated.Replicas}}')"
  say "Das laufende Backend-Image und die Replikazahl bleiben erhalten; ein Versionswechsel läuft über update.sh."
  deploy_stack "$ENV_FILE" "$STACK_FILE" "$STACK" "$run_image" "$run_replicas"
  wait_state "${STACK}_backend" Running 240 || warn "Backend meldet nicht 'Running': docker service ps ${STACK}_backend"
else
  step "Erster Deploy: Migration, dann Backend"
  want_replicas="$(env_get "$ENV_FILE" BACKEND_REPLICAS)"; want_replicas="${want_replicas:-1}"
  say "Deploy mit 0 Backend-Replikaten, die Migration läuft zuerst ..."
  deploy_stack "$ENV_FILE" "$STACK_FILE" "$STACK" "" 0
  rc=0; wait_state "${STACK}_migrate" Complete 300 || rc=$?
  [ "$rc" = 0 ] || die "Migrationsjob nicht abgeschlossen (docker service logs ${STACK}_migrate prüfen; meist stimmen Datenbank-Host, Benutzer oder Passwort nicht)."
  say "Migration abgeschlossen, starte das Backend ..."
  deploy_stack "$ENV_FILE" "$STACK_FILE" "$STACK" "" "$want_replicas"
  wait_state "${STACK}_backend" Running 240 || warn "Backend meldet nicht 'Running': docker service ps ${STACK}_backend"
fi
port="$(env_get "$ENV_FILE" PUBLISHED_PORT)"; port="${port:-18080}"
if command -v curl >/dev/null 2>&1; then
  ok=0; deadline=$((SECONDS + ${SETUP_HEALTH_WAIT:-60}))
  while :; do
    if curl -fsS --max-time 3 "http://127.0.0.1:${port}/ready" >/dev/null 2>&1; then ok=1; break; fi
    [ "$SECONDS" -lt "$deadline" ] || break
    sleep 3
  done
  if [ "$ok" = 1 ]; then say "GET http://127.0.0.1:${port}/ready -> 200"
  else warn "GET http://127.0.0.1:${port}/ready nicht erfolgreich (Datenbank, Migration und Secrets prüfen: docker service logs ${STACK}_backend)"; fi
fi
echo
say "Fertig. Weiter: Einstellungen/Secrets ändern mit settings.sh, Updates mit update.sh. Reverse Proxy und TLS liegen außerhalb des Stacks (docs/DEPLOYMENT.md)."
