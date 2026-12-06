# sauvegarde-postgresql

[![CI](https://github.com/gessie-steven/sauvegarde-postgresql/actions/workflows/ci.yml/badge.svg)](https://github.com/gessie-steven/sauvegarde-postgresql/actions/workflows/ci.yml)

Sauvegarde automatique de ta base PostgreSQL vers un stockage externe chiffré, avec un test de restauration automatisé chaque mois.

## Pourquoi

- **Une sauvegarde chez ton hébergeur ne suffit pas.** Si ton VPS est suspendu, piraté ou supprimé, les sauvegardes stockées au même endroit disparaissent avec lui. Elles doivent partir chez un autre fournisseur, payé séparément.
- **Une sauvegarde jamais restaurée ne garantit rien.** Archive vide, corrompue, incomplète, mot de passe perdu : on ne le découvre que le jour où on en a besoin. Ce dépôt restaure donc ta dernière archive chaque mois, dans une base jetable, et vérifie qu'elle contient bien tes données.

## Comment ça marche

```
   Ton VPS                                   Stockage externe (autre fournisseur)
 ┌──────────────────────────────┐
 │ cron, chaque nuit à 3 h      │
 │ backup.sh                    │
 │  1. pg_dump -Fc              │
 │  2. vérifie l'archive        │          ┌──────────────────────────────┐
 │  3. empreinte SHA-256        │ chiffré  │ ma_base-AAAA-MM-JJ_0300.dump │
 │  4. envoi rclone ────────────┼─────────▶│ ma_base-..._0300.dump.sha256 │
 │  5. rotation 7 j, 4 s, 6 m   │ (crypt)  │ secrets : ...tar.gz          │
 │  6. secrets (.env) à part    │          └──────────────┬───────────────┘
 └──────────────────────────────┘                         │
                                                          │
 ┌──────────────────────────────┐                         │
 │ cron, le 1er du mois à 5 h   │◀── dernière archive ────┘
 │ restore-test.sh              │
 │  1. archive récente ?        │
 │  2. empreinte intacte ?      │
 │  3. PostgreSQL jetable,      │
 │     sans réseau              │
 │  4. restaure, compte lignes  │
 │  5. efface tout              │
 └──────────────────────────────┘

  Chaque script prévient healthchecks.io : alerte s'il échoue,
  mais aussi s'il ne s'est pas lancé.
```

## Démarrage rapide

1. **Crée un stockage chez un autre fournisseur** que ton hébergeur (bucket privé compatible S3, par exemple), avec une alerte de facturation.
2. **Installe les outils** sur ton serveur : `postgresql-client` à la même version majeure que ta base, `rclone`, `curl`, et Docker pour le test de restauration.
3. **Configure rclone** : un remote `stockage` vers ton bucket, puis un remote chiffré `crypt` nommé `coffre` par-dessus. Range ses mots de passe hors du serveur.
4. **Copie `backup.env.example`** vers `/etc/sauvegarde-postgresql/backup.env` (chmod 600), remplis-le, mets le mot de passe PostgreSQL dans `~/.pgpass` (chmod 600).
5. **Lance `backup.sh --dry-run`**, puis `backup.sh`, puis `restore-test.sh`, et planifie-les avec cron.

Le détail, commande par commande : [docs/INSTALLATION.md](docs/INSTALLATION.md).

## Configuration

Toute la configuration est lue depuis `/etc/sauvegarde-postgresql/backup.env` (autre chemin avec `--config <fichier>`). Le modèle commenté est [backup.env.example](backup.env.example). Aucun mot de passe n'y figure : PostgreSQL lit le sien dans `~/.pgpass` (ou `PGPASSFILE`), et le chiffrement est assuré par le remote rclone `crypt`.

| Variable | Défaut | Rôle |
|---|---|---|
| `DB_HOST` | *(socket local)* | Hôte PostgreSQL. Vide : socket local |
| `DB_PORT` | `5432` | Port PostgreSQL |
| `DB_USER` | *(obligatoire)* | Rôle PostgreSQL utilisé pour l'export |
| `DB_NAME` | *(obligatoire)* | Base à sauvegarder, sert aussi à nommer les archives |
| `DOCKER_CONTAINER` | *(vide)* | Si défini, `pg_dump` tourne dans ce conteneur (`docker exec`) |
| `BACKUP_DIR` | `/var/backups/sauvegarde-postgresql` | Dossier local des archives |
| `REMOTE` | `coffre:sauvegardes/ma_base` | Stockage externe chiffré (remote rclone) |
| `KEEP_DAILY` | `7` | Archives les plus récentes conservées |
| `KEEP_WEEKLY` | `4` | Semaines ISO dont on garde la dernière archive |
| `KEEP_MONTHLY` | `6` | Mois dont on garde la dernière archive |
| `KEEP_LOCAL_DAYS` | `2` | Jours de conservation des copies locales |
| `SECRETS_PATHS` | *(vide)* | Fichiers sensibles à sauvegarder à part, séparés par des espaces |
| `SECRETS_REMOTE` | `coffre:secrets/ma_base` | Destination des secrets, avec la même rotation |
| `HEALTHCHECK_URL` | *(vide)* | URL du check healthchecks.io de la sauvegarde |
| `MAX_AGE_HOURS` | `36` | Test en échec si la dernière archive est plus vieille |
| `PG_MAJOR` | `16` | Version majeure du PostgreSQL jetable (`postgres:<PG_MAJOR>-alpine`) |
| `CHECK_TABLES` | *(vide)* | Tables contrôlées, au format `table:minimum`, ex. `clients:1 commandes:1` |
| `CHECK_FRESHNESS` | *(vide)* | Colonne dont la date la plus récente est affichée, ex. `commandes.created_at` |
| `RESTORE_HEALTHCHECK_URL` | *(vide)* | URL du check healthchecks.io du test de restauration |

Les archives sont nommées `<DB_NAME>-<AAAA-MM-JJ_HHMM>.dump`, chacune accompagnée de son empreinte `.sha256`, dans un seul dossier : `rclone lsf --include "*.dump" coffre:sauvegardes/ma_base | sort | tail` liste toujours les plus récentes.

## Les scripts

**`backup.sh`** exporte la base (`pg_dump -Fc`), vérifie que l'archive n'est pas vide et qu'elle est lisible (`pg_restore --list`), calcule son empreinte, envoie les deux fichiers et vérifie leur présence et leur taille sur le stockage. Il sauvegarde ensuite les secrets à part, applique la rotation « grand-père, père, fils » puis nettoie les copies locales. Un verrou empêche deux exécutions simultanées. Options : `--dry-run`, `--config`, `--help`.

**`restore-test.sh`** automatise les étapes 1 à 4 de [docs/RESTAURATION.md](docs/RESTAURATION.md) :
- il télécharge la dernière archive et échoue si elle est trop ancienne ;
- il vérifie l'empreinte ;
- il restaure dans un PostgreSQL jetable lancé sans accès réseau ;
- il contrôle les tables de `CHECK_TABLES` ;
- il efface tout.

Il fonctionne sous Linux et macOS.

Tous deux s'arrêtent avec un code non nul au moindre problème et préviennent healthchecks.io (`/start`, succès, `/fail`). Un ping qui échoue ne fait jamais échouer la sauvegarde.

## Planification (crontab)

```cron
0 3 * * * /opt/sauvegarde-postgresql/backup.sh --config /etc/sauvegarde-postgresql/backup.env
0 5 1 * * /opt/sauvegarde-postgresql/restore-test.sh --config /etc/sauvegarde-postgresql/backup.env
```

## La checklist en une minute

- [ ] Sauvegarde automatique, chiffrée, chez un **autre fournisseur**, payé séparément
- [ ] Plusieurs versions conservées (jours, semaines, mois)
- [ ] Secrets (`.env`, clés) sauvegardés à part et rangés hors du serveur
- [ ] Alerte si la sauvegarde échoue **ou ne tourne plus**
- [ ] Test de restauration **mensuel**, dans une base isolée, avec comparaison des comptages
- [ ] Alertes de facturation chez l'hébergeur et chez le stockage
- [ ] Procédure « vraie panne » écrite, et testée au moins une fois

## Tests

`test/run-e2e.sh` lance une base PostgreSQL 16 de test avec des données fictives (`test/docker-compose.yml`) et utilise comme stockage un dossier local chiffré par un remote rclone `crypt`, sans aucun service externe. Il vérifie :

- la sauvegarde, le chiffrement réel du stockage et le verrou ;
- la rotation sur 120 jours de sauvegardes simulées et le `--dry-run` ;
- le mode `DOCKER_CONTAINER` ;
- la restauration ;
- le rejet d'une archive corrompue, tronquée ou trop ancienne.

La CI GitHub lance `shellcheck`, `bash -n` puis ce test à chaque envoi.

```bash
./test/run-e2e.sh      # Linux, avec docker, rclone, postgresql-client et flock
```

## Documentation

- [docs/INSTALLATION.md](docs/INSTALLATION.md) : installation pas à pas sur un VPS Ubuntu
- [docs/RESTAURATION.md](docs/RESTAURATION.md) : restaurer une sauvegarde, à la main ou en cas de vraie panne

## Licence

[MIT](LICENSE), One Way Groupe.

---

Tech Brief · One Way Groupe
