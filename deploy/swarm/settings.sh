#!/usr/bin/env bash
# Changes settings and rotates secrets of a running Timetrack Swarm stack. The env file (`.env`) and the Docker secrets
# are the only places; this script is the one way to touch them after setup.sh.
#
# Usage: deploy/swarm/settings.sh [--env-file FILE] [--stack-file FILE] COMMAND [options]
#   show                         settings of the env file and the state of every secret (names only, never values)
#   set KEY=VALUE [KEY=VALUE..]  validated change of a stack variable (only variables that stack.yaml reads); takes effect with `apply`
#   unset KEY [KEY..]            removes a variable (the stack default applies again)
#   secret-rotate KIND [options] replaces a secret: KIND = db | smtp | oidc | apns (value is typed, hidden) or
#                                storage | vapid (a new random key). A Docker secret cannot be changed, so the script creates
#                                <name>_<UTC time stamp>, points the env file at it, rolls the stack and removes the old secret.
#       --value-file FILE        take the new value from a file instead of the terminal (apns: the .p8 file; at the prompt the
#                                .p8 content can be pasted instead of a path)
#       --yes                    no confirmation (needed for vapid without a terminal)
#       --accept-data-loss       storage only: a new key makes stored S3 credentials and group link tokens unreadable
#       --no-apply               only create the secret and change the env file; roll out later with `apply`
#       --keep-old               do not remove the old secret
#   apply                        deploys the stack with the current env file (running image and replica count are kept; a stack
#                                with 0 replicas, e.g. after a failed first run, starts the cold way: migration, then the backend)
# Language: code and comments are English, all output for the operator is German.
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ENV_FILE=""; STACK_FILE="$SCRIPT_DIR/stack.yaml"; STACK_ARG=""
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"
trap tt_cleanup EXIT

while [ $# -gt 0 ]; do
  case "$1" in
    --env-file) ENV_FILE="${2:?Wert für --env-file fehlt}"; shift 2 ;;
    --stack-file) STACK_FILE="${2:?Wert für --stack-file fehlt}"; shift 2 ;;
    --stack) STACK_ARG="${2:?Wert für --stack fehlt}"; shift 2 ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) break ;;
  esac
done
[ $# -gt 0 ] || { echo "Befehl fehlt (show, set, unset, secret-rotate, apply; siehe --help)" >&2; exit 64; }
CMD="$1"; shift

if [ -z "$ENV_FILE" ]; then
  ENV_FILE="$(find_env_file "$SCRIPT_DIR")"
  [ -n "$ENV_FILE" ] || die "Keine .env gefunden (weder im Wurzelordner noch neben dem Skript). Zuerst setup.sh ausführen oder --env-file angeben."
  case "$ENV_FILE" in "$(env_file_for "$SCRIPT_DIR")") ;; */stack.env) warn "Die Datei $ENV_FILE ist ein älterer Name: setup.sh zieht sie nach .env um (vorhandene Secrets bleiben)." ;; esac
fi
[ -f "$ENV_FILE" ] || die "Env-Datei nicht gefunden: $ENV_FILE"
[ -f "$STACK_FILE" ] || die "Stack-Datei nicht gefunden: $STACK_FILE"
STACK="${STACK_ARG:-$(env_get "$ENV_FILE" TIMETRACK_STACK)}"; STACK="${STACK:-timetrack}"
valid_stack "$STACK" || die "ungültiger Stack-Name"

# Deploys the env file; the running backend keeps its image and replica count (a version change belongs to update.sh).
apply_stack() {
  need docker
  say "Rolle den Stack '$STACK' mit der aktuellen Env-Datei aus ..."
  rollout_stack "$ENV_FILE" "$STACK_FILE" "$STACK"
  say "Stack ausgerollt."
}

cmd_show() {
  local known kind name state
  echo "Env-Datei: $ENV_FILE   Stack: $STACK"
  echo "Einstellungen (ohne die Secret-Namen):"
  grep -v '^#' "$ENV_FILE" | grep -v '^SECRET_' | grep . | sed 's/^/  /' || true
  echo "Geheimnisse (nur Namen und Zustand, nie die Werte):"
  known=0; command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1 && known=1
  for kind in $SECRET_KINDS; do
    name="$(kind_name "$ENV_FILE" "$kind")"
    if [ "$known" = 1 ]; then if secret_exists "$name"; then state="vorhanden"; else state="FEHLT im Swarm"; fi; else state="(Docker nicht erreichbar)"; fi
    printf '  %-38s %-34s %s\n' "$(kind_label "$kind")" "$name" "$state"
  done
}

cmd_set() {
  [ $# -gt 0 ] || die "set braucht KEY=VALUE"
  local pair key value vars validator
  vars="$(stack_variables "$STACK_FILE")"
  # Check everything first, write afterwards: one bad value changes nothing.
  for pair in "$@"; do
    case "$pair" in *=*) ;; *) die "'$pair' ist nicht KEY=VALUE" ;; esac
    key="${pair%%=*}"; value="${pair#*=}"
    printf '%s\n' "$vars" | grep -qx "$key" || die "unbekannte Variable '$key' (nur Variablen, die stack.yaml liest)"
    case "$key" in SECRET_*_NAME) die "$key wird von secret-rotate verwaltet" ;; esac
    validator="$(validator_for "$key")"
    "$validator" "$value" || die "ungültiger Wert für $key"
    valid_plain "$value" || die "ungültiger Wert für $key"
  done
  for pair in "$@"; do env_set "$ENV_FILE" "${pair%%=*}" "${pair#*=}"; say "${pair%%=*} gesetzt."; done
  say "Wirksam wird die Änderung mit: settings.sh apply"
}

cmd_unset() {
  [ $# -gt 0 ] || die "unset braucht KEY"
  local key
  for key in "$@"; do
    case "$key" in SECRET_*_NAME|TIMETRACK_IMAGE|DB_HOST|PUBLIC_BASE_URL|WEBAUTHN_*) die "$key ist Pflicht und wird nicht entfernt" ;; esac
    env_unset "$ENV_FILE" "$key"; say "$key entfernt (es gilt wieder der Standard der Stack-Datei)."
  done
  say "Wirksam wird die Änderung mit: settings.sh apply"
}

read_hidden_twice() { # label -> HIDDEN
  local a b
  [ -t 0 ] || die "keine Terminal-Eingabe: --value-file verwenden"
  while :; do
    printf '%s (Eingabe wird nicht angezeigt): ' "$1"; IFS= read -rs a || die "Eingabe abgebrochen"; echo
    [ -n "$a" ] || { echo "  darf nicht leer sein" >&2; continue; }
    printf '%s (Wiederholung): ' "$1"; IFS= read -rs b || die "Eingabe abgebrochen"; echo
    [ "$a" = "$b" ] && { HIDDEN="$a"; return 0; }
    echo "  Eingaben stimmen nicht überein" >&2
  done
}

cmd_rotate() {
  [ $# -gt 0 ] || die "secret-rotate braucht KIND (db, smtp, oidc, apns, storage, vapid)"
  local kind="$1" file="" yes=0 loss=0 apply=1 keep=0 old new var stamp value="" a
  shift
  valid_kind "$kind" || die "unbekanntes Secret '$kind' (db, smtp, oidc, apns, storage, vapid)"
  while [ $# -gt 0 ]; do
    case "$1" in
      --value-file) file="${2:?Wert für --value-file fehlt}"; shift 2 ;;
      --yes|-y) yes=1; shift ;;
      --accept-data-loss) loss=1; shift ;;
      --no-apply) apply=0; shift ;;
      --keep-old) keep=1; shift ;;
      *) die "unbekannte Option: $1" ;;
    esac
  done
  need docker; need openssl
  docker info >/dev/null 2>&1 || die "Docker-Daemon nicht erreichbar"
  [ "$(docker info --format '{{.Swarm.LocalNodeState}}')" = active ] || die "kein aktiver Swarm auf diesem Host"

  case "$kind" in
    storage)
      [ "$loss" = 1 ] || die "Der Speicher-Schlüssel verschlüsselt die gespeicherten S3-Zugangsdaten und die Gruppen-Linktokens. Ein neuer Schlüssel macht beide unlesbar (S3-Zugangsdaten danach in der Verwaltung neu eintragen, Linktokens neu erzeugen). Zum Bestätigen: --accept-data-loss"
      value="$(gen_kind_value storage)" ;;
    vapid)
      if [ "$yes" = 0 ]; then
        [ -t 0 ] || die "Ein neuer VAPID-Schlüssel macht alle bestehenden Push-Abos ungültig (Geräte müssen Push neu aktivieren). Zum Bestätigen: --yes"
        printf 'Ein neuer VAPID-Schlüssel macht alle bestehenden Push-Abos ungültig. Fortfahren? [j/N] '; IFS= read -r a || die "Eingabe abgebrochen"
        case "$a" in j|J|ja|Ja|y|Y) ;; *) die "abgebrochen" ;; esac
      fi
      value="$(gen_kind_value vapid)" ;;
    apns)
      [ -n "$file" ] || { [ -t 0 ] && { read_apns_key; file="$KEY_FILE"; }; }
      [ -n "$file" ] || die "APNs-Schlüssel: --value-file <.p8-Datei> angeben"
      valid_p8 "$file" || die "APNs-Schlüssel ungültig" ;;
    *)
      if [ -n "$file" ]; then
        [ -r "$file" ] || die "--value-file nicht lesbar: $file"
        value="$(tr -d '\r\n' < "$file")"
      else read_hidden_twice "$(kind_label "$kind")"; value="$HIDDEN"; HIDDEN=""; fi
      [ -n "$value" ] || die "der neue Wert ist leer" ;;
  esac

  take_deploy_lock settings.sh
  old="$(kind_name "$ENV_FILE" "$kind")"
  stamp="$(date -u +%Y%m%d%H%M%S)"
  new="$(kind_default_name "$kind")_${stamp}"
  while secret_exists "$new"; do sleep 1; stamp="$(date -u +%Y%m%d%H%M%S)"; new="$(kind_default_name "$kind")_${stamp}"; done
  if [ "$kind" = apns ]; then secret_create "$new" < "$file"; else printf '%s' "$value" | secret_create "$new"; fi
  value=""
  say "Neues Secret '$new' angelegt (Wert nicht angezeigt)."
  var="$(kind_env_var "$kind")"
  env_set "$ENV_FILE" "$var" "$new"

  if [ "$kind" = db ]; then
    local dbuser; dbuser="$(env_get "$ENV_FILE" DB_USER)"; dbuser="${dbuser:-timetrack}"
    echo
    echo "Datenbank-Schritt: Das neue Passwort muss auch beim Datenbank-Benutzer gesetzt sein, sonst startet das Backend nicht:"
    echo "  ALTER USER '${dbuser}'@'%' IDENTIFIED BY '<das neue Passwort>';"
    echo "Laufende Verbindungen bleiben bis zum Neustart gültig; das Ausrollen unten startet die Replikate neu."
    if [ "$apply" = 1 ] && [ "$yes" = 0 ] && [ -t 0 ]; then
      printf 'Passwort in der Datenbank ist geändert? Enter zum Ausrollen, Strg-C zum Abbrechen: '; IFS= read -r a || true
    fi
  fi

  if [ "$apply" = 0 ]; then
    say "Die Env-Datei zeigt jetzt auf '$new'. Ausrollen mit: settings.sh apply (danach das alte Secret '$old' mit docker secret rm entfernen)."
    return 0
  fi
  if ! ( apply_stack ); then
    env_set "$ENV_FILE" "$var" "$old"
    warn "Ausrollen fehlgeschlagen: die Env-Datei zeigt wieder auf '$old'. Der Stack wird auf den alten Stand zurückgesetzt ..."
    # Swarm releases a secret only after the tasks that used it are gone: remove the new one once the stack runs on the old one again.
    if ( apply_stack ); then
      if secret_rm_wait "$new" "${SETUP_SECRET_RM_WAIT:-90}"; then
        die "Rotation von '$kind' fehlgeschlagen. Zurückgesetzt: Stack läuft mit '$old', das neue Secret '$new' ist entfernt. Ursache prüfen (docker service logs ${STACK}_backend) und wiederholen."
      fi
      die "Rotation von '$kind' fehlgeschlagen. Zurückgesetzt: Stack läuft mit '$old'. Das neue Secret '$new' ist NOCH VORHANDEN (Docker meldet: ${SECRET_RM_ERR:-keine Meldung}); Swarm gibt es meist erst nach kurzer Zeit frei: docker secret rm $new. Ursache prüfen (docker service logs ${STACK}_backend)."
    fi
    die "Rotation von '$kind' fehlgeschlagen und das Zurücksetzen auf '$old' ebenfalls. Die Env-Datei zeigt auf '$old'; das neue Secret '$new' ist NOCH VORHANDEN. Stack prüfen (docker service ps ${STACK}_backend), mit settings.sh apply erneut ausrollen, dann docker secret rm $new."
  fi
  if [ "$keep" = 1 ] || [ "$old" = "$new" ]; then say "Altes Secret '$old' bleibt (--keep-old)."
  elif secret_rm_wait "$old" "${SETUP_SECRET_RM_WAIT:-90}"; then say "Altes Secret '$old' entfernt."
  else warn "Altes Secret '$old' wurde nicht entfernt (Docker meldet: ${SECRET_RM_ERR:-keine Meldung}). Später: docker secret rm $old"; fi
  say "Rotation von '$kind' fertig."
}

case "$CMD" in
  show) cmd_show ;;
  set) cmd_set "$@" ;;
  unset) cmd_unset "$@" ;;
  secret-rotate) cmd_rotate "$@" ;;
  apply) need docker; take_deploy_lock settings.sh; apply_stack ;;
  *) echo "unbekannter Befehl: $CMD (show, set, unset, secret-rotate, apply)" >&2; exit 64 ;;
esac
