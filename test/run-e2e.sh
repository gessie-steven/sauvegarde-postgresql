#!/usr/bin/env bash
#
# Test de bout en bout : sauvegarde, rotation, puis restauration, sans aucun service
# externe. Le « stockage externe » est un dossier local enveloppé dans un remote
# rclone crypt, comme en production. Prévu pour Linux (CI GitHub).
#
# Prérequis : bash, docker (avec compose), rclone, postgresql-client, flock, curl.
#
# Tech Brief · One Way Groupe · Licence MIT

set -euo pipefail
umask 077

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$ROOT/test/.tmp"
COMPOSE=(docker compose -f "$ROOT/test/docker-compose.yml")
REMOTE="coffre:sauvegardes/ma_base"
SECRETS_REMOTE="coffre:secrets/ma_base"
PASSED=0

say() { printf '\n==> %s\n' "$*"; }
ok() {
  PASSED=$((PASSED + 1))
  printf '  OK  %s\n' "$*"
}
fail() {
  printf '  ÉCHEC  %s\n' "$*" >&2
  exit 1
}
dumps() { rclone lsf --files-only --include 'ma_base-*.dump' "$REMOTE" | sort; }
# Liste d'abord, cherche ensuite : « rclone … | grep -q » sous pipefail peut répondre
# « absent » à tort (grep s'arrête tôt, rclone reçoit SIGPIPE).
has_remote() {
  local listing
  listing="$(rclone lsf --files-only "${2:-$REMOTE}")" || return 1
  printf '%s\n' "$listing" | grep -Fx -- "$1" >/dev/null
}

cleanup() {
  local status=$?
  if [ "$status" -ne 0 ]; then
    for log in "$T"/*.log; do
      [ -f "$log" ] || continue
      printf '\n--- %s ---\n' "$(basename "$log")" >&2
      tail -20 "$log" >&2
    done
    echo "Journal de la base de test :" >&2
    "${COMPOSE[@]}" logs --tail 30 db >&2 || true
  fi
  "${COMPOSE[@]}" down -v >/dev/null 2>&1 || true
  rm -rf "$T"
  exit "$status"
}
trap cleanup EXIT

say "Préparation"
rm -rf "$T"
mkdir -p "$T/local" "$T/stockage" "$T/fausses" "$T/corrompues"
"${COMPOSE[@]}" up -d --wait
ok "base PostgreSQL de test démarrée"

# Stockage « externe » : dossier local chiffré par un remote crypt nommé coffre.
export RCLONE_CONFIG="$T/rclone.conf"
cat >"$RCLONE_CONFIG" <<EOF
[stockage-test]
type = local

[coffre]
type = crypt
remote = stockage-test:$T/stockage
password = $(rclone obscure "mot-de-passe-de-chiffrement-de-test")
EOF

export PGPASSFILE="$T/pgpass"
echo "localhost:5433:ma_base:app_user:mot-de-passe-de-test" >"$PGPASSFILE"
chmod 600 "$PGPASSFILE"

echo "SECRET_KEY=valeur-fictive-de-test" >"$T/app.env"

CONFIG="$T/backup.env"
cat >"$CONFIG" <<EOF
DB_HOST=localhost
DB_PORT=5433
DB_USER=app_user
DB_NAME=ma_base
BACKUP_DIR=$T/local
REMOTE=$REMOTE
KEEP_DAILY=7
KEEP_WEEKLY=4
KEEP_MONTHLY=6
KEEP_LOCAL_DAYS=2
SECRETS_PATHS=$T/app.env
SECRETS_REMOTE=$SECRETS_REMOTE
MAX_AGE_HOURS=36
PG_MAJOR=16
CHECK_TABLES="clients:3 commandes:3 paiements:2"
CHECK_FRESHNESS=commandes.created_at
EOF
chmod 600 "$CONFIG"

# ---------------------------------------------------------------------------
say "1. Première sauvegarde"
"$ROOT/backup.sh" --config "$CONFIG"
LATEST="$(dumps | tail -1)"
[ -n "$LATEST" ] || fail "aucune archive sur le stockage"
ok "archive envoyée : $LATEST"
has_remote "$LATEST.sha256" ||
  fail "empreinte absente"
ok "empreinte envoyée"
[ -s "$T/local/$LATEST" ] ||
  fail "copie locale absente"
ok "copie locale conservée"
rclone lsf --files-only "$SECRETS_REMOTE" | grep '^ma_base-secrets-.*\.tar\.gz$' >/dev/null ||
  fail "secrets absents de $SECRETS_REMOTE"
ok "secrets envoyés à part"
if grep -rqa 'PGDMP' "$T/stockage" || [ -n "$(find "$T/stockage" -name '*ma_base*')" ]; then
  fail "des données ou des noms de fichiers sont stockés en clair"
fi
ok "stockage chiffré : ni contenu ni nom de fichier en clair"

# L'empreinte doit se vérifier après téléchargement, comme dans docs/RESTAURATION.md.
rclone copy "$REMOTE/$LATEST" "$T/verif/"
rclone copy "$REMOTE/$LATEST.sha256" "$T/verif/"
(cd "$T/verif" && sha256sum -c "$LATEST.sha256" >/dev/null) ||
  fail "sha256sum -c échoue"
ok "sha256sum -c réussit après téléchargement"

# ---------------------------------------------------------------------------
say "2. Verrou : deux sauvegardes ne tournent jamais en même temps"
# « exec sleep » : le processus tué est celui qui tient le verrou, qui est donc vraiment libéré.
(
  exec 8>"$T/local/.backup.lock"
  flock 8
  exec sleep 30
) &
HOLDER=$!
sleep 1
if "$ROOT/backup.sh" --config "$CONFIG" >"$T/verrou.log" 2>&1; then
  fail "une seconde sauvegarde a démarré malgré le verrou"
fi
grep -q 'déjà en cours' "$T/verrou.log" ||
  fail "message de verrou absent"
ok "seconde exécution refusée"
kill "$HOLDER" 2>/dev/null || true
wait "$HOLDER" 2>/dev/null || true

# ---------------------------------------------------------------------------
say "3. Rotation : 120 jours de sauvegardes simulées"
for i in $(seq 1 120); do
  name="ma_base-$(date -d "-$i day" '+%Y-%m-%d')_0300.dump"
  echo "archive fictive $i" >"$T/fausses/$name"
  (cd "$T/fausses" && sha256sum "$name" >"$name.sha256")
done
echo "fichier sans rapport" >"$T/fausses/notes.txt"
rclone copy "$T/fausses" "$REMOTE"
BEFORE="$(dumps | wc -l)"
ok "$BEFORE archives sur le stockage avant rotation"

"$ROOT/backup.sh" --config "$CONFIG" --dry-run >"$T/simulation.log" 2>&1
grep -q 'Supprimerait' "$T/simulation.log" ||
  fail "--dry-run n'annonce rien"
ok "--dry-run annonce les suppressions"
[ "$(dumps | wc -l)" -eq "$BEFORE" ] ||
  fail "--dry-run a modifié le stockage"
ok "--dry-run n'a rien supprimé ni envoyé"

"$ROOT/backup.sh" --config "$CONFIG"
AFTER="$(dumps | wc -l)"
ok "$AFTER archives après rotation"
[ "$AFTER" -le $((7 + 4 + 6)) ] || fail "trop d'archives conservées ($AFTER)"
[ "$AFTER" -ge 7 ] || fail "pas assez d'archives conservées ($AFTER)"

for i in $(seq 1 5); do
  name="ma_base-$(date -d "-$i day" '+%Y-%m-%d')_0300.dump"
  has_remote "$name" || fail "archive quotidienne récente supprimée : $name"
done
ok "les archives quotidiennes les plus récentes sont conservées"
for m in 1 2 3; do
  last_day="$(date -d "$(date '+%Y-%m-01') -$((m - 1)) month -1 day" '+%Y-%m-%d')"
  has_remote "ma_base-${last_day}_0300.dump" || fail "archive mensuelle du $last_day supprimée"
done
ok "la dernière archive de chacun des 3 mois précédents est conservée"
# Une archive de 40 à 60 jours qui n'est pas la dernière de son mois : ni quotidienne,
# ni hebdomadaire (4 semaines), ni mensuelle. Elle doit avoir disparu.
for i in $(seq 40 60); do
  [ "$(date -d "-$((i - 1)) day" '+%d')" = 01 ] && continue
  stale="ma_base-$(date -d "-$i day" '+%Y-%m-%d')_0300.dump"
  break
done
has_remote "$stale" && fail "archive intermédiaire non supprimée : $stale"
has_remote "$stale.sha256" && fail "empreinte d'archive supprimée restée : $stale.sha256"
ok "les archives intermédiaires et leurs empreintes sont supprimées"
while IFS= read -r name; do
  has_remote "$name.sha256" || fail "archive sans empreinte : $name"
done < <(dumps)
while IFS= read -r sum; do
  has_remote "${sum%.sha256}" || fail "empreinte orpheline : $sum"
done < <(rclone lsf --files-only --include 'ma_base-*.dump.sha256' "$REMOTE")
ok "chaque archive conservée a son empreinte, aucune empreinte orpheline"
has_remote notes.txt ||
  fail "notes.txt a été supprimé"
ok "les fichiers sans rapport ne sont jamais touchés"

# ---------------------------------------------------------------------------
say "4. Sauvegarde via docker exec (DOCKER_CONTAINER)"
sed -e 's/^DB_HOST=.*/DB_HOST=/' "$CONFIG" >"$T/backup-docker.env"
echo "DOCKER_CONTAINER=sauvegarde-test-db" >>"$T/backup-docker.env"
chmod 600 "$T/backup-docker.env"
"$ROOT/backup.sh" --config "$T/backup-docker.env"
ok "sauvegarde réussie en passant par le conteneur"

# ---------------------------------------------------------------------------
say "5. Test de restauration sur la dernière archive"
"$ROOT/restore-test.sh" --config "$CONFIG" | tee "$T/restauration.log"
grep -q 'Restauration OK' "$T/restauration.log" ||
  fail "restore-test.sh"
ok "restore-test.sh réussit"
grep -q 'clients : 3 ligne' "$T/restauration.log" ||
  fail "comptages absents"
ok "comptages vérifiés"

# ---------------------------------------------------------------------------
say "6. Une archive corrompue doit faire échouer le test"
REAL="$(dumps | tail -1)"
rclone copy "$REMOTE/$REAL" "$T/corrompues/"
rclone copy "$REMOTE/$REAL.sha256" "$T/corrompues/"
FUTURE="ma_base-$(date -d '+1 hour' '+%Y-%m-%d_%H%M').dump"

# a) contenu modifié, empreinte d'origine : la vérification SHA-256 doit échouer.
cp "$T/corrompues/$REAL" "$T/corrompues/$FUTURE"
printf 'CORRUPTION' | dd of="$T/corrompues/$FUTURE" bs=1 seek=200 conv=notrunc 2>/dev/null
sed "s/$REAL/$FUTURE/" "$T/corrompues/$REAL.sha256" >"$T/corrompues/$FUTURE.sha256"
rclone copy "$T/corrompues/$FUTURE" "$REMOTE"
rclone copy "$T/corrompues/$FUTURE.sha256" "$REMOTE"
if "$ROOT/restore-test.sh" --config "$CONFIG" >"$T/corrompue-a.log" 2>&1; then
  fail "restore-test.sh a accepté une archive dont l'empreinte ne correspond pas"
fi
grep -q 'empreinte' "$T/corrompue-a.log" ||
  fail "message d'empreinte absent"
ok "empreinte fausse détectée"

# b) archive tronquée avec une empreinte recalculée : la restauration doit échouer.
head -c 300 "$T/corrompues/$REAL" >"$T/corrompues/$FUTURE"
(cd "$T/corrompues" && sha256sum "$FUTURE" >"$FUTURE.sha256")
rclone copy "$T/corrompues/$FUTURE" "$REMOTE"
rclone copy "$T/corrompues/$FUTURE.sha256" "$REMOTE"
if "$ROOT/restore-test.sh" --config "$CONFIG" >"$T/corrompue-b.log" 2>&1; then
  fail "restore-test.sh a accepté une archive tronquée"
fi
ok "archive tronquée détectée"
rclone deletefile "$REMOTE/$FUTURE"
rclone deletefile "$REMOTE/$FUTURE.sha256"

# ---------------------------------------------------------------------------
say "7. Une sauvegarde trop ancienne doit faire échouer le test"
sed -e 's/^MAX_AGE_HOURS=.*/MAX_AGE_HOURS=0/' "$CONFIG" >"$T/backup-age.env"
chmod 600 "$T/backup-age.env"
mapfile -t remaining < <(dumps)
for name in "${remaining[@]}"; do
  [[ $name == *_0300.dump ]] || rclone deletefile "$REMOTE/$name"
done
if "$ROOT/restore-test.sh" --config "$T/backup-age.env" >"$T/age.log" 2>&1; then
  fail "restore-test.sh a accepté une archive trop ancienne"
fi
grep -q 'ne tourne plus' "$T/age.log" ||
  fail "message d'âge absent"
ok "archive trop ancienne détectée"

printf '\nTest de bout en bout réussi : %s vérifications.\n' "$PASSED"
