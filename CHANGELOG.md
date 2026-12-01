# Journal des changements

Format : une section par version (voir `version` dans `fxmanifest.lua`).
Les versions suivent [SemVer](https://semver.org/lang/fr/) : majeure = changement incompatible
(config, base, exports), mineure = fonctionnalité, correctif = bug.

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
