# Journal des changements

Format : une section par version (voir `version` dans `fxmanifest.lua`).
Les versions suivent [SemVer](https://semver.org/lang/fr/) : majeure = changement incompatible
(config, base, exports), mineure = fonctionnalité, correctif = bug.

## 2.0.0 — 2026-12-02

Corrections issues de l'audit du 2026-12-02. **Changement incompatible** : la config est
découpée en deux fichiers (reporter vos réglages, voir « Migration » ci-dessous).

### Sécurité
- « Dans l'eau » n'est plus piloté par le client : l'immersion doit être confirmée par la position
  serveur (`Policies.waterMaxZ`, `Policies.waterZones`). Un tricheur ne peut plus envoyer le
  véhicule d'un autre joueur en fourrière.
- Clone de plaque : un véhicule créé côté client ne remplace plus jamais un véhicule persistant
  en jeu (chemin `candidate` sans remplacement, anti-doublon) ; il est supprimé et signalé
  (`AntiDupe.clientCopies`).
- Réponse à une demande de snapshot liée au véhicule demandé (plus de contournement du rate limit).
- Correction de position (`applied`) : nombres finis, altitude plausible, cap normalisé.
- Rate limit appliqué avant toute journalisation (snapshots mal formés, panneau staff) ; au plus
  10 lignes de sécurité par joueur et par 5 min.
- Webhook Discord : mentions désactivées (`allowed_mentions`), texte client nettoyé, file plafonnée.
- Config serveur (`config/server.lua`) plus envoyée aux clients.

### Robustesse
- Un enregistrement fautif ne bloque plus son lot de sauvegarde : écriture un par un en cas
  d'échec, mise de côté 10 min après 3 échecs, alerte `save:failed`.
- Suppression SQL en échec rejouée au flush suivant (plus de réapparition au redémarrage).
- Démarrage entièrement protégé : en cas d'erreur, ressource inactive avec un message clair.
- Garde-fou contre une purge de masse au démarrage (`Garage.maxStalePurge`, `maxStaleRatio`).
- Arrêt : plus aucun accès base bloquant pendant le flush d'arrêt ; chaque véhicule dans sa
  propre transaction.
- `props_hash` normalisé en entier signé 32 bits (comme `model_hash`).

### Ajouté
- Export `GetStatus()` (prêt, erreur, files, échecs) pour le monitoring.
- Manifest : `/server:10731` et `/onesync` exigés (refus net au démarrage).
- Avertissement si la persistance intégrée de qbx_core (`qbx:enableVehiclePersistence`) est active.
- Migration `002_drop_unused_indexes` : retrait de `idx_chunk` et `idx_citizenid` (inutilisés).
- Tests : 30 scénarios serveur, 12 tests client, 15 tests SQL, 4 tests fuzz (failles de l'audit).

### Modifié
- CI : jeton en lecture seule, action épinglée par SHA, luacheck en version fixe, MariaDB 10.6 et
  10.11, plus de double exécution push + pull request.

### Migration depuis 1.1.0
1. Reporter vos réglages de `config.lua` dans `config/shared.lua` (langue, adaptateurs, chunks,
   déformation, déclencheurs client, commande joueur) et `config/server.lua` (tout le reste).
2. Ajouter dans `server.cfg` : `add_ace resource.ox_lib command.add_ace allow` (si absent) et
   `setr qbx:enableVehiclePersistence false`.
3. Si des véhicules sont garés dans des lacs : déclarer `Policies.waterZones`.

## 1.1.0 — 2026-12-01

### Ajouté
- Exclusion des shells et intérieurs par routing buckets et zones (`Config.Exclusions`).
- Simulateur resmon (`tools/resmon_sim.lua`, rapport `docs/RESMON.md`).
- Trafic PNJ ignoré par l'anti-doublon (`Config.AntiDupe`).
- Évaluation incrémentale des joueurs en mouvement (compteurs par chunk, cellules de 50 m).
- Migrations SQL versionnées (`sql/migrations/`, table `persist_schema`), remplacent `sql/install.sql`.
- Vérification automatique GitHub Actions (`./tools/check.sh` à chaque push).
- Suites de tests : client simulé, fuzz, SQL réel.

### Modifié
- Optimisations resmon : empreinte rapide des snapshots, file de réception cadencée, lecture des
  véhicules garés par tranches, tick du streamer étalé, spawns limités par joueur (voir `docs/RESMON.md`).
- Code découpé par responsabilité : `antidupe`, `snapshots`, `proximity`.

### Corrigé
- Snapshot de despawn toujours refusé (propriétaire forcément éloigné).
- Boucles de fond arrêtées définitivement par une erreur Lua (maintenant protégées).
- `/pprofile` : statistiques de snapshots.
- Restart txAdmin annoncé plusieurs fois : une seule sauvegarde à la fois.
- Petite fuite mémoire côté client (anti-rebond des dégâts).

## 1.0.0 — 2026-12-01
- Première version complète (phases 2 à 8 du plan) : persistance, streaming par chunks,
  sauvegarde write-behind, déformation, sécurité, menus et outils staff, politiques.
