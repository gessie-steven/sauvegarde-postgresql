# Installation pas à pas sur un VPS Ubuntu

Ce guide installe la sauvegarde automatique sur un VPS Ubuntu (22.04 ou 24.04) qui héberge ta base PostgreSQL. Compte une demi-heure. Les commandes se lancent avec un compte qui a les droits `sudo`.

**Le principe :** un utilisateur système dédié, `sauvegarde`, exporte la base chaque nuit et envoie l'archive chiffrée chez un autre fournisseur que ton hébergeur. Une fois par mois, un test restaure la dernière archive dans une base jetable pour prouver qu'elle fonctionne.

---

## 1. Choisir le stockage externe

Prends un stockage **chez un autre fournisseur que ton hébergeur, payé séparément** : si ton VPS est suspendu ou supprimé, tes sauvegardes doivent rester accessibles. N'importe quel stockage compatible S3 convient (Backblaze B2, Scaleway, OVHcloud, AWS S3…), ou un autre serveur en SFTP.

Chez ce fournisseur :

1. Crée un **bucket privé**.
2. Crée une **clé d'accès limitée à ce bucket**, avec les droits lecture, écriture et suppression.
3. Active si possible le **verrouillage d'objets** (Object Lock), ou au moins la conservation des versions supprimées pendant quelques jours : un pirate qui prendrait la main sur ton serveur ne pourrait pas effacer tes sauvegardes.
4. Active une **alerte de facturation**, chez ce fournisseur **et** chez ton hébergeur.

## 2. Installer les outils

### Client PostgreSQL à la même version majeure que le serveur

Vérifie la version du serveur :

```bash
sudo -u postgres psql -tAc "show server_version"     # par exemple 16.4
```

Installe le client de la même version majeure depuis le dépôt officiel de PostgreSQL :

```bash
sudo apt install -y postgresql-common
sudo /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh
sudo apt install -y postgresql-client-16      # remplace 16 par ta version majeure
pg_dump --version
```

> Ta base tourne dans Docker ? Tu peux sauter cette étape : renseigne `DOCKER_CONTAINER` à l'étape 6 et le script lancera `pg_dump` dans le conteneur, qui a forcément la bonne version.

### rclone, curl et util-linux

```bash
sudo apt install -y rclone curl util-linux
rclone version
```

### Docker, pour le test de restauration

Le test mensuel restaure l'archive dans un PostgreSQL jetable lancé avec Docker. Installe Docker en suivant la documentation officielle de Docker pour Ubuntu, si ce n'est pas déjà fait.

## 3. Créer l'utilisateur et les dossiers

```bash
sudo adduser --system --group --home /var/lib/sauvegarde sauvegarde
sudo install -d -o sauvegarde -g sauvegarde -m 700 /var/backups/sauvegarde-postgresql
sudo install -d -o sauvegarde -g sauvegarde -m 700 /etc/sauvegarde-postgresql
```

Le test de restauration lance Docker : ajoute l'utilisateur au groupe `docker`. Attention, ce groupe donne des droits équivalents à `root` sur la machine. Si tu préfères, lance plutôt le test de restauration depuis une autre machine, par exemple ton ordinateur (le script fonctionne aussi sous macOS).

```bash
sudo usermod -aG docker sauvegarde
```

## 4. Installer les scripts

```bash
sudo git clone https://github.com/gessie-steven/sauvegarde-postgresql.git /opt/sauvegarde-postgresql
sudo chmod 755 /opt/sauvegarde-postgresql/backup.sh /opt/sauvegarde-postgresql/restore-test.sh
```

## 5. Créer l'accès à la base

### Un rôle PostgreSQL en lecture seule

Dans PostgreSQL, crée un rôle qui peut lire la base sans pouvoir la modifier :

```sql
CREATE ROLE sauvegarde LOGIN PASSWORD 'un-mot-de-passe-long-et-aleatoire';
GRANT CONNECT ON DATABASE ma_base TO sauvegarde;
GRANT pg_read_all_data TO sauvegarde;     -- PostgreSQL 14 et plus
```

### Le fichier .pgpass

Le mot de passe va dans `~/.pgpass`, jamais dans la configuration :

```bash
sudo -u sauvegarde sh -c 'umask 077; echo "localhost:5432:ma_base:sauvegarde:un-mot-de-passe-long-et-aleatoire" > ~/.pgpass'
sudo -u sauvegarde chmod 600 /var/lib/sauvegarde/.pgpass
```

Teste la connexion :

```bash
sudo -u sauvegarde psql -h localhost -U sauvegarde -d ma_base -c "select 1"
```

## 6. Configurer rclone : stockage, puis coffre chiffré

Toute la configuration rclone appartient à l'utilisateur `sauvegarde` :

```bash
sudo -u sauvegarde rclone config
```

**a) Le remote de stockage**, nommé `stockage` :

- `n` (nouveau remote), nom : `stockage` ;
- type : `s3` (ou `b2`, `sftp`… selon ton fournisseur) ;
- renseigne la clé d'accès et le point de terminaison donnés par ton fournisseur.

**b) Le remote chiffré**, nommé `coffre`, posé par-dessus :

- `n`, nom : `coffre` ;
- type : `crypt` ;
- remote : `stockage:nom-de-ton-bucket` ;
- chiffrement des noms de fichiers : `standard` ;
- chiffrement des noms de dossiers : `true` ;
- mot de passe : laisse rclone en **générer un** (choix `g`, 256 bits) ;
- second mot de passe (sel) : génère-le aussi.

> **Range immédiatement les deux mots de passe du coffre dans ton gestionnaire de mots de passe, hors du serveur.** Sans eux, tes sauvegardes sont illisibles pour toujours, y compris pour toi. Garde aussi une copie de `rclone.conf` hors du serveur : les mots de passe qu'il contient sont seulement masqués, pas chiffrés.

Vérifie les permissions et teste :

```bash
sudo -u sauvegarde chmod 600 /var/lib/sauvegarde/.config/rclone/rclone.conf
sudo -u sauvegarde rclone mkdir coffre:sauvegardes/ma_base
sudo -u sauvegarde rclone lsf coffre:
```

## 7. Écrire la configuration

```bash
sudo cp /opt/sauvegarde-postgresql/backup.env.example /etc/sauvegarde-postgresql/backup.env
sudo chown sauvegarde:sauvegarde /etc/sauvegarde-postgresql/backup.env
sudo chmod 600 /etc/sauvegarde-postgresql/backup.env
sudo nano /etc/sauvegarde-postgresql/backup.env
```

Renseigne au minimum `DB_HOST`, `DB_PORT`, `DB_USER`, `DB_NAME`, `REMOTE` et `CHECK_TABLES` (deux ou trois tables importantes de ton application). Le tableau complet des variables est dans le [README](../README.md#configuration).

> Le fichier appartient à l'utilisateur `sauvegarde`, qui lance les scripts, et lui seul peut le lire (600). Il ne contient aucun mot de passe : ceux-ci sont dans `.pgpass` et `rclone.conf`, eux aussi en 600.

**Secrets de l'application.** Indique dans `SECRETS_PATHS` les fichiers sans lesquels une base restaurée serait inutilisable, comme le `.env` de ton application (clés de chiffrement, clé secrète). L'utilisateur `sauvegarde` doit pouvoir les lire :

```bash
sudo setfacl -m u:sauvegarde:r /var/www/app/.env
```

## 8. Créer les deux alertes sur healthchecks.io

Une alerte qui ne se déclenche que lorsque le script échoue ne voit pas le pire cas : le script qui ne tourne plus du tout. healthchecks.io (ou un service compatible) te prévient dans les deux cas.

1. Crée un check **« Sauvegarde ma_base »** : planification cron `0 3 * * *`, fuseau horaire de ton serveur, délai de grâce d'une heure. Copie son URL dans `HEALTHCHECK_URL`.
2. Crée un check **« Test de restauration ma_base »** : planification `0 5 1 * *`, délai de grâce de deux heures. Copie son URL dans `RESTORE_HEALTHCHECK_URL`.
3. Branche une notification sur ton email ou ta messagerie.

## 9. Premier lancement

**D'abord en simulation :** l'export et les vérifications ont lieu, mais rien n'est envoyé ni supprimé.

```bash
sudo -u sauvegarde /opt/sauvegarde-postgresql/backup.sh \
  --config /etc/sauvegarde-postgresql/backup.env --dry-run
```

**Puis pour de vrai :**

```bash
sudo -u sauvegarde /opt/sauvegarde-postgresql/backup.sh \
  --config /etc/sauvegarde-postgresql/backup.env
sudo -u sauvegarde rclone lsf coffre:sauvegardes/ma_base
```

Tu dois voir l'archive `.dump` et son `.sha256`. Sur healthchecks.io, le check de sauvegarde doit être passé au vert.

## 10. Premier test de restauration

```bash
sudo -u sauvegarde /opt/sauvegarde-postgresql/restore-test.sh \
  --config /etc/sauvegarde-postgresql/backup.env
```

Le script doit finir par `Restauration OK`, avec le nombre de lignes de chaque table de `CHECK_TABLES`. Compare ces nombres à ceux de ta base de production. Note la durée affichée : c'est un ordre de grandeur du temps de restauration le jour d'une vraie panne.

## 11. Planifier

```bash
sudo crontab -u sauvegarde -e
```

Ajoute :

```cron
0 3 * * * /opt/sauvegarde-postgresql/backup.sh --config /etc/sauvegarde-postgresql/backup.env >> /var/backups/sauvegarde-postgresql/backup.log 2>&1
0 5 1 * * /opt/sauvegarde-postgresql/restore-test.sh --config /etc/sauvegarde-postgresql/backup.env >> /var/backups/sauvegarde-postgresql/restore-test.log 2>&1
```

Le lendemain matin, vérifie sur healthchecks.io que la sauvegarde de 3 h est bien passée.

## Et ensuite

- **Chaque mois :** le test de restauration tourne seul. Si healthchecks t'alerte, traite-le comme une panne.
- **Au moins une fois :** déroule à la main la procédure « En cas de vraie panne » de [RESTAURATION.md](RESTAURATION.md) sur une machine neuve. C'est le seul moyen de savoir combien de temps elle prend.
- **À chaque mise à jour majeure de PostgreSQL :** mets à jour le client (`postgresql-client-XX`) et `PG_MAJOR`.

---

Tech Brief · One Way Groupe
