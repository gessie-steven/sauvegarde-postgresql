# Restaurer une sauvegarde (et la tester régulièrement)

Une sauvegarde jamais restaurée ne garantit rien. Ce guide montre comment récupérer une archive depuis ton stockage externe, la restaurer **dans une base de test**, vérifier qu'elle est complète, puis tout effacer. Fais cet exercice au moins une fois par mois, et chronomètre-le : c'est le temps qu'il te faudra le jour d'une vraie panne.

> **Règle d'or : ne restaure jamais directement dans ta base de production.** Une erreur de nom de base, et c'est ta production qui est écrasée.

---

## Avant de commencer

Ce guide suppose que tes sauvegardes sont faites selon les règles de l'art :

- **Format compressé de PostgreSQL** : `pg_dump -Fc`, une archive par sauvegarde, datée (`ma_base-2026-12-06_0300.dump`).
- **Stockage externe**, chez un **autre fournisseur** que ton hébergeur et **payé séparément** : si ton VPS est suspendu, tes sauvegardes ne doivent pas l'être aussi.
- **Chiffrées avant l'envoi**. Avec rclone, utilise un remote de type `crypt` par-dessus ton stockage (ici nommé `coffre:`).
- **Plusieurs versions conservées**, par exemple 7 quotidiennes, 4 hebdomadaires et 6 mensuelles, pour pouvoir revenir avant une erreur découverte tard.
- **Une empreinte (SHA-256)** enregistrée avec chaque archive.
- **Les secrets sauvegardés à part, eux aussi chiffrés** : fichier `.env` et clés de chiffrement de l'application. Sans eux, des données chiffrées restaurées restent illisibles.

Il te faut aussi :

- une machine de test : ton ordinateur, ou un conteneur Docker jetable ;
- **la même version majeure de PostgreSQL** que ta production (par exemple 16). `pg_restore` ne lit pas les archives d'une version plus récente que la sienne ;
- le mot de passe de chiffrement rclone, rangé **hors du serveur** dans ton gestionnaire de mots de passe.

---

## 1. Récupérer la dernière archive

Travaille dans un dossier privé, jamais dans un dossier partagé comme `/tmp` : l'archive contient toutes les données de tes clients.

```bash
umask 077
WORK="$(mktemp -d)"

rclone lsf --include "*.dump" coffre:sauvegardes/ma_base | sort | tail -5   # les 5 archives les plus récentes
ARCHIVE="ma_base-2026-12-06_0300.dump"                       # choisis la dernière

rclone copy "coffre:sauvegardes/ma_base/$ARCHIVE" "$WORK/"
rclone copy "coffre:sauvegardes/ma_base/$ARCHIVE.sha256" "$WORK/"
```

**Vérifie que la dernière archive est récente.** Si la plus récente date d'il y a trois jours, ta sauvegarde automatique est cassée : c'est la première chose à réparer.

**Vérifie que l'archive n'est pas abîmée :**

```bash
cd "$WORK" && sha256sum -c "$ARCHIVE.sha256"     # doit afficher : OK (sur Mac : shasum -a 256 -c)
pg_restore --list "$WORK/$ARCHIVE" | head        # doit afficher le sommaire, sans erreur
```

---

## 2. Restaurer dans une base de test isolée

Le plus sûr est un PostgreSQL jetable dans Docker, **sans accès réseau**. Il ne peut alors joindre ni ta production ni Internet.

```bash
docker run -d --name restore-test --network none \
  -e POSTGRES_PASSWORD="$(openssl rand -hex 16)" postgres:16-alpine
until docker exec restore-test pg_isready -U postgres >/dev/null 2>&1; do sleep 2; done

docker exec restore-test createdb -U postgres ma_base_test
docker exec -i restore-test pg_restore -U postgres -d ma_base_test \
  --no-owner --no-privileges --exit-on-error < "$WORK/$ARCHIVE"
```

- `--exit-on-error` arrête tout à la première erreur, au lieu de te laisser croire qu'une restauration à moitié faite a réussi.
- `--no-owner --no-privileges` évite les erreurs liées aux utilisateurs PostgreSQL qui n'existent pas sur la machine de test.

> **Ancienne archive au format `.sql.gz` ?** Restaure-la avec
> `gunzip -c archive.sql.gz | docker exec -i restore-test psql -U postgres -d ma_base_test -v ON_ERROR_STOP=1`.
> `ON_ERROR_STOP=1` joue le même rôle que `--exit-on-error`.

---

## 3. Vérifier que les données sont complètes

Une restauration « sans erreur » ne prouve pas que les données sont toutes là. Vérifie trois choses.

**Les tables sont présentes :**

```bash
docker exec restore-test psql -U postgres -d ma_base_test -c "\dt"
```

**Le nombre de lignes correspond à la production.** Lance la même requête des deux côtés : en production, en lecture seule ; puis sur la base de test.

```sql
SELECT 'clients' AS table_name, count(*) FROM clients
UNION ALL SELECT 'commandes', count(*) FROM commandes
UNION ALL SELECT 'paiements', count(*) FROM paiements;
```

De petits écarts sont normaux : des lignes ont pu être ajoutées depuis l'heure de la sauvegarde. Une table vide ou un écart important, non.

**Les données sont fraîches :** la ligne la plus récente doit dater d'avant l'heure de la sauvegarde, et de peu.

```sql
SELECT max(created_at) FROM commandes;
```

**Idéalement, fais aussi un test fonctionnel :** démarre une copie de ton application branchée sur cette base de test, et vérifie qu'on peut se connecter et afficher un client. C'est le seul vrai test.

---

## 4. Nettoyer

La base de test et l'archive contiennent des données personnelles : ne les laisse pas traîner.

```bash
docker rm -f restore-test
rm -rf "$WORK"
```

**Note le résultat** : date, archive testée, durée, comptages, problèmes rencontrés. Un simple tableau suffit. Le jour d'une vraie panne, tu sauras combien de temps prévoir et ce qui a déjà marché.

---

## 5. Automatiser le test et être alerté

Un test manuel finit toujours par être oublié.

- **Mets les étapes 1 à 4 dans un script** lancé une fois par mois par cron ou par un timer systemd, sur une machine qui a accès au stockage.
- **Le script doit échouer bruyamment** si quelque chose ne va pas : `set -euo pipefail`, plus un test sur les comptages, par exemple « au moins 1 client ».
- **Branche une alerte** avec un service comme healthchecks.io : il te prévient si le test échoue, **mais aussi s'il ne s'est pas lancé du tout**. Fais pareil pour la sauvegarde quotidienne.
- **Active une alerte de facturation** chez ton hébergeur **et** chez ton fournisseur de stockage. Un VPS suspendu pour impayé est une panne comme une autre.

---

## En cas de vraie panne

1. **Garde ton calme et ne touche à rien sur l'ancien serveur** s'il est encore accessible : il contient peut-être des données plus récentes que ta dernière sauvegarde.
2. **Prépare le nouveau serveur** : même version majeure de PostgreSQL, base vide créée avec le bon propriétaire.
3. **Récupère et vérifie la dernière archive** (étape 1), ainsi que tes secrets (`.env`, clés de chiffrement).
4. **Restaure dans la vraie base** cette fois, avec la commande de l'étape 2. Remplace `ma_base_test` par le nom de ta base et retire `--no-owner` si tu as recréé les mêmes utilisateurs PostgreSQL.
5. **Vérifie les données** (étape 3), **puis seulement** redéploie l'application avec ses secrets et teste une connexion réelle.
6. **Remets les sauvegardes automatiques en route sur le nouveau serveur, immédiatement**, et lance-en une à la main pour vérifier qu'elle arrive bien sur le stockage externe.
7. **Préviens tes utilisateurs** si des données saisies entre la dernière sauvegarde et la panne sont perdues.

---

## La checklist en une minute

- [ ] Sauvegarde automatique, chiffrée, chez un **autre fournisseur**, payé séparément
- [ ] Plusieurs versions conservées (jours, semaines, mois)
- [ ] Secrets (`.env`, clés) sauvegardés à part et rangés hors du serveur
- [ ] Alerte si la sauvegarde échoue **ou ne tourne plus**
- [ ] Test de restauration **mensuel**, dans une base isolée, avec comparaison des comptages
- [ ] Alertes de facturation chez l'hébergeur et chez le stockage
- [ ] Procédure « vraie panne » écrite, et testée au moins une fois

---

Tech Brief · One Way Groupe
