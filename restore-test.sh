#!/usr/bin/env bash
#
# restore-test.sh : test de restauration automatisé (étapes 1 à 4 de docs/RESTAURATION.md).
#
# Télécharge la dernière archive, vérifie qu'elle est récente et intacte, la
# restaure dans un PostgreSQL jetable sans accès réseau, contrôle les tables
# et le nombre de lignes, puis efface tout. Fonctionne sous Linux et macOS.
#
# Tech Brief · One Way Groupe · Licence MIT

set -euo pipefail
umask 077

CONFIG="/etc/sauvegarde-postgresql/backup.env"
WORK=""
CONTAINER=""
SECONDS=0

usage() {
  cat <<'EOF'
Utilisation : restore-test.sh [--config <fichier>] [--help]

Restaure ta dernière sauvegarde dans une base de test jetable et vérifie
qu'elle est complète. Ne touche jamais à ta base de production.

Options :
  --config <fichier>  Fichier de configuration
                      (défaut : /etc/sauvegarde-postgresql/backup.env)
  --help              Affiche cette aide
EOF
}

log() { printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
warn() { log "ATTENTION : $*" >&2; }
die() {
  log "ERREUR : $*" >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --config)
      [ $# -ge 2 ] || die "--config attend un chemin de fichier."
      CONFIG="$2"
      shift 2
      ;;
    --config=*)
      CONFIG="${1#--config=}"
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      die "Option inconnue : $1"
      ;;
  esac
done

[ -f "$CONFIG" ] || die "Fichier de configuration introuvable : $CONFIG"
[ -r "$CONFIG" ] || die "Fichier de configuration illisible : $CONFIG"

# shellcheck source=/dev/null
. "$CONFIG"

DB_NAME="${DB_NAME:-}"
REMOTE="${REMOTE:-coffre:sauvegardes/ma_base}"
REMOTE="${REMOTE%/}"
MAX_AGE_HOURS="${MAX_AGE_HOURS:-36}"
PG_MAJOR="${PG_MAJOR:-16}"
CHECK_TABLES="${CHECK_TABLES:-}"
CHECK_FRESHNESS="${CHECK_FRESHNESS:-}"
RESTORE_HEALTHCHECK_URL="${RESTORE_HEALTHCHECK_URL:-}"

[ -n "$DB_NAME" ] || die "DB_NAME n'est pas défini dans $CONFIG."
case "$DB_NAME" in
  *[!A-Za-z0-9_-]*) die "DB_NAME ne doit contenir que des lettres, chiffres, _ et -." ;;
esac
for var in MAX_AGE_HOURS PG_MAJOR; do
  case "${!var}" in
    '' | *[!0-9]*) die "$var doit être un nombre entier (valeur actuelle : '${!var}')." ;;
  esac
done

need() { command -v "$1" >/dev/null 2>&1 || die "Commande introuvable : $1. $2"; }
need rclone "Installe-la (voir docs/INSTALLATION.md)."
need docker "Le test restaure dans un PostgreSQL jetable lancé avec Docker."
need openssl "Elle génère le mot de passe du PostgreSQL jetable."
[ -z "$RESTORE_HEALTHCHECK_URL" ] || need curl "Elle sert à prévenir healthchecks.io."

if command -v sha256sum >/dev/null 2>&1; then
  sha256_check() { sha256sum -c "$@"; }
elif command -v shasum >/dev/null 2>&1; then
  sha256_check() { shasum -a 256 -c "$@"; }
else
  die "Ni sha256sum ni shasum n'est disponible."
fi

# Convertit l'horodatage d'un nom d'archive (AAAA-MM-JJ_HHMM) en secondes depuis 1970.
if date --version >/dev/null 2>&1; then
  stamp_to_epoch() { date -d "${1%_*} ${1#*_}" '+%s'; }
else
  stamp_to_epoch() { date -j -f '%Y-%m-%d_%H%M' "$1" '+%s'; }
fi

ping_healthcheck() {
  [ -n "$RESTORE_HEALTHCHECK_URL" ] || return 0
  curl -fsS -m 10 --retry 3 --retry-delay 5 -o /dev/null "${RESTORE_HEALTHCHECK_URL%/}$1" ||
    warn "Impossible de joindre healthchecks ($1)."
  return 0
}

cleanup() {
  local status=$?
  [ -z "$CONTAINER" ] || docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  [ -z "$WORK" ] || rm -rf "$WORK"
  if [ "$status" -ne 0 ]; then
    log "Test de restauration en ÉCHEC (code $status). Ta sauvegarde n'est pas fiable : corrige-la."
    ping_healthcheck /fail
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

ping_healthcheck /start

# Étape 1 : récupérer la dernière archive, dans un dossier privé.
WORK="$(mktemp -d)"
re="^${DB_NAME}-([0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4})\.dump\$"

LISTING="$(rclone lsf --files-only "$REMOTE")" || die "Impossible de lister $REMOTE."
ARCHIVE=""
while IFS= read -r name; do
  [[ $name =~ $re ]] || continue
  if [ -z "$ARCHIVE" ] || [[ $name > $ARCHIVE ]]; then ARCHIVE="$name"; fi
done <<<"$LISTING"
[ -n "$ARCHIVE" ] || die "Aucune archive ${DB_NAME}-*.dump sur $REMOTE."
[[ $ARCHIVE =~ $re ]]
STAMP="${BASH_REMATCH[1]}"

AGE_HOURS=$((($(date '+%s') - $(stamp_to_epoch "$STAMP")) / 3600))
log "Dernière archive : $ARCHIVE (il y a $AGE_HOURS h)."
[ "$AGE_HOURS" -le "$MAX_AGE_HOURS" ] ||
  die "La dernière archive a plus de $MAX_AGE_HOURS h : ta sauvegarde automatique ne tourne plus."

rclone copy "$REMOTE/$ARCHIVE" "$WORK/" || die "Téléchargement de $ARCHIVE impossible."
rclone copy "$REMOTE/$ARCHIVE.sha256" "$WORK/" || die "Téléchargement de $ARCHIVE.sha256 impossible."
[ -s "$WORK/$ARCHIVE" ] || die "Archive téléchargée vide."

(cd "$WORK" && sha256_check "$ARCHIVE.sha256") ||
  die "L'empreinte SHA-256 ne correspond pas : l'archive est abîmée."

# Étape 2 : PostgreSQL jetable, sans réseau, puis restauration.
CONTAINER="restore-test-$$"
TEST_DB="${DB_NAME}_test"
log "Démarrage d'un PostgreSQL $PG_MAJOR jetable, sans accès réseau."
docker run -d --name "$CONTAINER" --network none \
  -e POSTGRES_PASSWORD="$(openssl rand -hex 16)" \
  "postgres:${PG_MAJOR}-alpine" >/dev/null || die "Lancement du conteneur de test impossible."

# localhost (et non le socket) : on attend le vrai serveur, pas celui de l'initialisation.
tries=0
until docker exec "$CONTAINER" pg_isready -h localhost -U postgres >/dev/null 2>&1; do
  tries=$((tries + 1))
  [ "$tries" -lt 60 ] || die "Le PostgreSQL de test ne démarre pas."
  sleep 2
done

if command -v pg_restore >/dev/null 2>&1; then
  pg_restore --list "$WORK/$ARCHIVE" >/dev/null || die "pg_restore --list ne lit pas l'archive."
else
  docker exec -i "$CONTAINER" pg_restore --list <"$WORK/$ARCHIVE" >/dev/null ||
    die "pg_restore --list ne lit pas l'archive."
fi

psql_test() { docker exec "$CONTAINER" psql -U postgres -d "$TEST_DB" -v ON_ERROR_STOP=1 -tAc "$1"; }

docker exec "$CONTAINER" createdb -U postgres "$TEST_DB"
docker exec -i "$CONTAINER" pg_restore -U postgres -d "$TEST_DB" \
  --no-owner --no-privileges --exit-on-error <"$WORK/$ARCHIVE" ||
  die "La restauration a échoué."
log "Archive restaurée dans la base de test $TEST_DB."

# Étape 3 : tables présentes, nombre de lignes suffisant, fraîcheur.
ident_re='^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)?$'
TABLE_COUNT="$(psql_test "select count(*) from pg_tables where schemaname not in ('pg_catalog', 'information_schema')")"
[ "$TABLE_COUNT" -gt 0 ] || die "Aucune table dans l'archive restaurée."
SUMMARY="tables : $TABLE_COUNT"

set -f
for item in $CHECK_TABLES; do
  table="${item%%:*}"
  min=1
  [ "$item" = "$table" ] || min="${item#*:}"
  [[ $table =~ $ident_re ]] || die "Nom de table invalide dans CHECK_TABLES : $table"
  case "$min" in '' | *[!0-9]*) die "Minimum invalide dans CHECK_TABLES : $item" ;; esac
  [ "$(psql_test "select to_regclass('$table') is not null")" = t ] ||
    die "Table absente de la sauvegarde : $table"
  count="$(psql_test "select count(*) from $table")"
  log "  $table : $count ligne(s) (minimum $min)"
  [ "$count" -ge "$min" ] || die "$table n'a que $count ligne(s), $min attendue(s) au minimum."
  SUMMARY="$SUMMARY, $table : $count"
done
set +f

if [ -n "$CHECK_FRESHNESS" ]; then
  column="${CHECK_FRESHNESS##*.}"
  table="${CHECK_FRESHNESS%.*}"
  [[ $table =~ $ident_re && $column =~ ^[A-Za-z_][A-Za-z0-9_]*$ && $table != "$CHECK_FRESHNESS" ]] ||
    die "CHECK_FRESHNESS doit être de la forme table.colonne : $CHECK_FRESHNESS"
  latest="$(psql_test "select coalesce(max($column)::text, 'aucune ligne') from $table")"
  log "  Donnée la plus récente ($CHECK_FRESHNESS) : $latest"
  SUMMARY="$SUMMARY, plus récent : $latest"
fi

# Étape 4 : le nettoyage (conteneur et dossier de travail) est fait par cleanup().
log "Restauration OK en ${SECONDS} s. Archive testée : $ARCHIVE. $SUMMARY."
ping_healthcheck ""
