#!/usr/bin/env bash
#
# backup.sh : sauvegarde PostgreSQL vers un stockage externe chiffré (rclone crypt).
#
# Exporte la base avec pg_dump au format compressé, vérifie l'archive, calcule son
# empreinte SHA-256, envoie les deux fichiers sur le stockage externe, vérifie
# qu'ils y sont bien, puis applique la rotation « grand-père, père, fils ».
#
# Tech Brief · One Way Groupe · Licence MIT

set -euo pipefail
umask 077

CONFIG="/etc/sauvegarde-postgresql/backup.env"
DRY_RUN=0
TMP_DIR=""
ROTATION_FAILED=0

usage() {
  cat <<'EOF'
Utilisation : backup.sh [--config <fichier>] [--dry-run] [--help]

Sauvegarde ta base PostgreSQL vers ton stockage externe chiffré.

Options :
  --config <fichier>  Fichier de configuration
                      (défaut : /etc/sauvegarde-postgresql/backup.env)
  --dry-run           Fais l'export et les vérifications, puis affiche ce qui
                      serait envoyé et supprimé, sans rien envoyer ni supprimer
  --help              Affiche cette aide

Le modèle de configuration est backup.env.example.
EOF
}

log() { printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
warn() { log "ATTENTION : $*" >&2; }
die() {
  log "ERREUR : $*" >&2
  exit 1
}

# ---------------------------------------------------------------------------
# Arguments et configuration
# ---------------------------------------------------------------------------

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
    --dry-run)
      DRY_RUN=1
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
if [ -n "$(find "$CONFIG" -perm -004 2>/dev/null)" ]; then
  warn "$CONFIG est lisible par tout le monde. Fais : chmod 600 $CONFIG"
fi

# shellcheck source=/dev/null
. "$CONFIG"

DB_HOST="${DB_HOST:-}"
DB_PORT="${DB_PORT:-5432}"
DB_USER="${DB_USER:-}"
DB_NAME="${DB_NAME:-}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/sauvegarde-postgresql}"
REMOTE="${REMOTE:-coffre:sauvegardes/ma_base}"
KEEP_DAILY="${KEEP_DAILY:-7}"
KEEP_WEEKLY="${KEEP_WEEKLY:-4}"
KEEP_MONTHLY="${KEEP_MONTHLY:-6}"
KEEP_LOCAL_DAYS="${KEEP_LOCAL_DAYS:-2}"
HEALTHCHECK_URL="${HEALTHCHECK_URL:-}"
SECRETS_PATHS="${SECRETS_PATHS:-}"
SECRETS_REMOTE="${SECRETS_REMOTE:-coffre:secrets/ma_base}"
DOCKER_CONTAINER="${DOCKER_CONTAINER:-}"

[ -n "$DB_USER" ] || die "DB_USER n'est pas défini dans $CONFIG."
[ -n "$DB_NAME" ] || die "DB_NAME n'est pas défini dans $CONFIG."
case "$DB_NAME" in
  *[!A-Za-z0-9_-]*) die "DB_NAME ne doit contenir que des lettres, chiffres, _ et - (il sert aussi à nommer les archives)." ;;
esac
for var in DB_PORT KEEP_DAILY KEEP_WEEKLY KEEP_MONTHLY KEEP_LOCAL_DAYS; do
  case "${!var}" in
    '' | *[!0-9]*) die "$var doit être un nombre entier (valeur actuelle : '${!var}')." ;;
  esac
done
[ "$KEEP_DAILY" -ge 1 ] || die "KEEP_DAILY doit valoir au moins 1."
REMOTE="${REMOTE%/}"
SECRETS_REMOTE="${SECRETS_REMOTE%/}"

# ---------------------------------------------------------------------------
# Outils
# ---------------------------------------------------------------------------

need() { command -v "$1" >/dev/null 2>&1 || die "Commande introuvable : $1. $2"; }

need rclone "Installe-la (voir docs/INSTALLATION.md)."
need flock "Elle fait partie du paquet util-linux."
if [ -n "$DOCKER_CONTAINER" ]; then
  need docker "DOCKER_CONTAINER est défini : Docker est nécessaire."
else
  need pg_dump "Installe postgresql-client à la même version majeure que ton serveur."
fi
[ -z "$HEALTHCHECK_URL" ] || need curl "Elle sert à prévenir healthchecks.io."
[ -z "$SECRETS_PATHS" ] || need tar "Elle sert à archiver les secrets."

if command -v sha256sum >/dev/null 2>&1; then
  sha256() { sha256sum "$@"; }
elif command -v shasum >/dev/null 2>&1; then
  sha256() { shasum -a 256 "$@"; }
else
  die "Ni sha256sum ni shasum n'est disponible."
fi

if date --version >/dev/null 2>&1; then
  iso_week() { date -d "$1" '+%G-W%V'; }
else
  iso_week() { date -j -f '%Y-%m-%d' "$1" '+%G-W%V'; }
fi

# ---------------------------------------------------------------------------
# Signaux healthchecks.io : un échec du ping ne fait jamais échouer la sauvegarde
# ---------------------------------------------------------------------------

ping_healthcheck() {
  [ -n "$HEALTHCHECK_URL" ] || return 0
  if [ "$DRY_RUN" -eq 1 ]; then
    log "[simulation] Signal healthchecks non envoyé : ${HEALTHCHECK_URL%/}$1"
    return 0
  fi
  curl -fsS -m 10 --retry 3 --retry-delay 5 -o /dev/null "${HEALTHCHECK_URL%/}$1" ||
    warn "Impossible de joindre healthchecks ($1). La sauvegarde continue."
  return 0
}

on_exit() {
  local status=$?
  [ -z "$TMP_DIR" ] || rm -rf "$TMP_DIR"
  if [ "$status" -ne 0 ]; then
    log "Sauvegarde en échec (code $status)."
    ping_healthcheck /fail
  fi
  exit "$status"
}
trap on_exit EXIT
trap 'exit 130' INT TERM

# ---------------------------------------------------------------------------
# Verrou : une seule sauvegarde à la fois
# ---------------------------------------------------------------------------

mkdir -p "$BACKUP_DIR"
exec 9>"$BACKUP_DIR/.backup.lock"
flock -n 9 || die "Une sauvegarde est déjà en cours (verrou $BACKUP_DIR/.backup.lock)."

[ "$DRY_RUN" -eq 0 ] || log "Mode simulation : rien ne sera envoyé ni supprimé."
ping_healthcheck /start

STAMP="$(date '+%Y-%m-%d_%H%M')"
ARCHIVE_NAME="${DB_NAME}-${STAMP}.dump"
TMP_DIR="$(mktemp -d)"
if [ "$DRY_RUN" -eq 1 ]; then
  WORK_DIR="$TMP_DIR"
else
  WORK_DIR="$BACKUP_DIR"
fi
ARCHIVE_PATH="$WORK_DIR/$ARCHIVE_NAME"

# ---------------------------------------------------------------------------
# Fonctions
# ---------------------------------------------------------------------------

# Exporte la base. L'archive n'apparaît sous son vrai nom qu'une fois complète.
dump_database() {
  local partial="$ARCHIVE_PATH.partial"
  local args=(pg_dump -Fc --no-owner --no-privileges --no-password -U "$DB_USER" -d "$DB_NAME")
  [ -z "$DB_HOST" ] || args+=(-h "$DB_HOST" -p "$DB_PORT")

  if [ -n "$DOCKER_CONTAINER" ]; then
    log "Export de $DB_NAME dans le conteneur $DOCKER_CONTAINER."
    docker exec "$DOCKER_CONTAINER" "${args[@]}" >"$partial" || {
      rm -f "$partial"
      die "pg_dump a échoué dans le conteneur $DOCKER_CONTAINER."
    }
  else
    log "Export de $DB_NAME (${DB_HOST:-socket local}:$DB_PORT)."
    "${args[@]}" -f "$partial" || {
      rm -f "$partial"
      die "pg_dump a échoué. Vérifie la connexion et ~/.pgpass (ou PGPASSFILE)."
    }
  fi
  mv "$partial" "$ARCHIVE_PATH"
}

# Une archive vide ou illisible doit faire échouer la sauvegarde.
verify_archive() {
  [ -s "$ARCHIVE_PATH" ] || die "L'archive est vide : $ARCHIVE_PATH"
  if command -v pg_restore >/dev/null 2>&1; then
    pg_restore --list "$ARCHIVE_PATH" >/dev/null || die "pg_restore --list ne lit pas l'archive."
  elif [ -n "$DOCKER_CONTAINER" ]; then
    docker exec -i "$DOCKER_CONTAINER" pg_restore --list <"$ARCHIVE_PATH" >/dev/null ||
      die "pg_restore --list ne lit pas l'archive."
  else
    die "pg_restore est introuvable : impossible de vérifier l'archive."
  fi
  log "Archive vérifiée : $ARCHIVE_NAME ($(wc -c <"$ARCHIVE_PATH" | tr -d ' ') octets)."
}

# Empreinte avec le nom seul, pour que « sha256sum -c » marche après téléchargement.
write_checksum() {
  local dir="$1" name="$2"
  (cd "$dir" && sha256 "$name" >"$name.sha256")
}

# Envoie un fichier et son empreinte, puis vérifie leur présence et la taille.
upload_pair() {
  local dir="$1" name="$2" remote="$3" listing size expected
  if [ "$DRY_RUN" -eq 1 ]; then
    log "[simulation] Enverrait $name et $name.sha256 vers $remote"
    return 0
  fi
  rclone copy "$dir/$name" "$remote" || die "Envoi de $name vers $remote impossible."
  rclone copy "$dir/$name.sha256" "$remote" || die "Envoi de $name.sha256 vers $remote impossible."

  listing="$(rclone lsf --files-only --format ps --separator '|' "$remote")" ||
    die "Impossible de relire $remote après l'envoi."
  expected="$(wc -c <"$dir/$name" | tr -d ' ')"
  size="$(printf '%s\n' "$listing" | awk -F'|' -v n="$name" '$1 == n { print $2 }')"
  [ "$size" = "$expected" ] ||
    die "$name absent ou incomplet sur $remote (taille lue : '${size:-aucune}', attendue : $expected)."
  printf '%s\n' "$listing" | awk -F'|' -v n="$name.sha256" '$1 == n { found = 1 } END { exit !found }' ||
    die "$name.sha256 absent de $remote."
  log "Envoyé et vérifié sur $remote : $name et $name.sha256"
}

contains() { case " $1 " in *" $2 "*) return 0 ;; esac; return 1; }

# Vrai si la liste (une entrée par ligne) contient exactement cette ligne. Pas de
# « … | grep -q » : sous pipefail, l'arrêt anticipé de grep peut donner un faux « absent ».
has_line() { case $'\n'"$1"$'\n' in *$'\n'"$2"$'\n'*) return 0 ;; esac; return 1; }

# Rotation « grand-père, père, fils » dans un seul dossier plat.
# $1 stockage, $2 préfixe des noms, $3 extension, $4 archive à ne jamais supprimer.
rotate_remote() {
  local remote="$1" prefix="$2" ext="$3" current="$4"
  local listing re name day week month keep
  local archives="" kept="" weeks="" months="" daily=0 weekly=0 monthly=0 deleted=0

  if ! listing="$(rclone lsf --files-only "$remote")"; then
    warn "Liste de $remote illisible : rotation annulée, rien n'est supprimé."
    return 0
  fi
  re="^${prefix}([0-9]{4}-[0-9]{2}-[0-9]{2})_[0-9]{4}${ext//./\\.}\$"

  while IFS= read -r name; do
    [[ $name =~ $re ]] && archives="$archives$name"$'\n'
  done <<<"$listing"
  if [ "$DRY_RUN" -eq 1 ] && ! has_line "$archives" "$current"; then
    archives="$archives$current"$'\n'
  fi
  if [ -z "$archives" ]; then
    warn "Aucune archive reconnue sur $remote : rotation annulée."
    return 0
  fi

  while IFS= read -r name; do
    [ -n "$name" ] || continue
    [[ $name =~ $re ]]
    day="${BASH_REMATCH[1]}"
    week="$(iso_week "$day")"
    month="${day%-*}"
    keep=0

    if [ "$daily" -lt "$KEEP_DAILY" ]; then
      keep=1
      daily=$((daily + 1))
    fi
    if ! contains "$weeks" "$week"; then
      weeks="$weeks $week"
      if [ "$weekly" -lt "$KEEP_WEEKLY" ]; then
        keep=1
        weekly=$((weekly + 1))
      fi
    fi
    if ! contains "$months" "$month"; then
      months="$months $month"
      if [ "$monthly" -lt "$KEEP_MONTHLY" ]; then
        keep=1
        monthly=$((monthly + 1))
      fi
    fi
    [ "$name" != "$current" ] || keep=1

    if [ "$keep" -eq 1 ]; then
      kept="$kept $name"
    else
      delete_remote_file "$remote" "$name" && deleted=$((deleted + 1))
    fi
  done < <(printf '%s' "$archives" | sort -r)

  # Empreintes orphelines (leur archive n'existe plus du tout) : on les retire aussi.
  # Celles des archives traitées plus haut sont déjà conservées ou supprimées avec elles.
  while IFS= read -r name; do
    case "$name" in *"$ext.sha256") ;; *) continue ;; esac
    [[ ${name%.sha256} =~ $re ]] || continue
    has_line "$archives" "${name%.sha256}" && continue
    delete_remote_file "$remote" "$name" sha
  done <<<"$listing"

  log "Rotation de $remote : $(printf '%s' "$kept" | wc -w | tr -d ' ') archive(s) conservée(s), $deleted supprimée(s)."
}

# Supprime une archive et son empreinte (ou seulement l'empreinte si $3 = sha).
delete_remote_file() {
  local remote="$1" name="$2" only="${3:-}" target
  for target in "$name" "$name.sha256"; do
    [ "$only" != sha ] || [ "$target" = "$name" ] || continue
    if [ "$only" != sha ] && [ "$target" = "$name.sha256" ] &&
      ! has_line "$listing" "$target"; then
      continue
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
      log "[simulation] Supprimerait $remote/$target"
    elif rclone deletefile "$remote/$target"; then
      log "Supprimé : $remote/$target"
    else
      warn "Suppression impossible : $remote/$target"
      ROTATION_FAILED=1
    fi
  done
}

backup_secrets() {
  local name="${DB_NAME}-secrets-${STAMP}.tar.gz" path
  local -a paths
  read -r -a paths <<<"$SECRETS_PATHS"
  for path in "${paths[@]}"; do
    [ -e "$path" ] || die "Secret introuvable : $path (voir SECRETS_PATHS)."
  done
  # Les secrets ne restent jamais sur le disque local : archive dans le dossier temporaire.
  tar -czf "$TMP_DIR/$name" -- "${paths[@]}" 2>/dev/null || die "Archivage des secrets impossible."
  write_checksum "$TMP_DIR" "$name"
  log "Secrets archivés : ${#paths[@]} fichier(s)."
  upload_pair "$TMP_DIR" "$name" "$SECRETS_REMOTE"
  rotate_remote "$SECRETS_REMOTE" "${DB_NAME}-secrets-" ".tar.gz" "$name"
}

rotate_local() {
  local minutes=$((KEEP_LOCAL_DAYS * 1440)) action=(-delete)
  [ "$DRY_RUN" -eq 0 ] || action=()
  find "$BACKUP_DIR" -maxdepth 1 -type f \
    \( -name "${DB_NAME}-*.dump" -o -name "${DB_NAME}-*.dump.sha256" \) \
    ! -name "$ARCHIVE_NAME" ! -name "$ARCHIVE_NAME.sha256" \
    -mmin +"$minutes" -print ${action[@]+"${action[@]}"} |
    while IFS= read -r old; do
      if [ "$DRY_RUN" -eq 1 ]; then
        log "[simulation] Supprimerait la copie locale $old"
      else
        log "Copie locale supprimée : $old"
      fi
    done
}

# ---------------------------------------------------------------------------
# Déroulé
# ---------------------------------------------------------------------------

START_TIME="$(date +%s)"

dump_database
verify_archive
write_checksum "$WORK_DIR" "$ARCHIVE_NAME"
upload_pair "$WORK_DIR" "$ARCHIVE_NAME" "$REMOTE"
[ -z "$SECRETS_PATHS" ] || backup_secrets
rotate_remote "$REMOTE" "${DB_NAME}-" ".dump" "$ARCHIVE_NAME"
rotate_local

[ "$ROTATION_FAILED" -eq 0 ] ||
  die "La sauvegarde est envoyée, mais certaines suppressions ont échoué : vérifie $REMOTE."

log "Sauvegarde terminée en $(($(date +%s) - START_TIME)) s : $ARCHIVE_NAME"
ping_healthcheck ""
