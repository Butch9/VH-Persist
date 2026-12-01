# qbx_persistence

Persistance des véhicules pour serveur FiveM **Qbox** : véhicules personnels laissés dans le monde et véhicules staff, conservés **après un restart**, avec streaming par chunks (une entité n'existe que près d'un joueur).

> Documentation complète rédigée en phase 8. Plan d'architecture : [`docs/PLAN.md`](docs/PLAN.md). Tests en jeu : [`TESTS.md`](TESTS.md).

## Installation rapide
1. Copier ce dépôt dans `resources/[qbx]/qbx_persistence` (le dossier **doit** s'appeler `qbx_persistence`).
2. `ensure qbx_persistence` après `ox_lib`, `oxmysql`, `qbx_core`, `qbx_vehicles`, `qbx_garages`.
3. Les tables sont créées automatiquement (`Database.autoInstall`), ou importer `sql/install.sql`.

## Vérification statique (développement)
`./tools/check.sh` : syntaxe Lua 5.4 (`luac5.4 -p`), `luacheck`, locales, cohérence des events, tests unitaires.
