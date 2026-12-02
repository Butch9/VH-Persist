# Consignes pour Claude (dépôt qbx_persistence)

## Git
- Le propriétaire du dépôt a autorisé le **push direct sur `main`** pour toute la suite (décision du 2026-12-01).
  Plus besoin de pull request, sauf demande explicite.
- Messages de commit en français, clairs, un commit par changement cohérent.

## Tests obligatoires avant chaque push
- `./tools/check.sh` doit afficher **OK** : syntaxe, luacheck, locales, events, tests unitaires,
  simulation serveur, simulation client, fuzz, SQL réel (si MariaDB local).
- Tout nouveau comportement doit être couvert par un test dans `tools/` (scénario serveur ou client, fuzz ou SQL),
  et sa checklist en jeu ajoutée à `TESTS.md`.
- Performances : cibles resmon `0.00` au repos et ≤ `0.02` lors des actions. Tout changement qui touche une boucle,
  le streamer, la sauvegarde ou le client doit être mesuré avec `RESMON=1 ./tools/check.sh` (docs/RESMON.md) :
  pas de régression par rapport au tableau du rapport.
- Mettre à jour `README.md` (config, choix et hypothèses, checklist d'intégration) quand le comportement change.

## Schéma SQL et versions
- Toute modification du schéma = nouveau fichier `sql/migrations/NNN_nom.sql` + son nom ajouté à `MIGRATIONS`
  dans `server/db.lua`. Ne jamais modifier une migration déjà livrée.
- Incrémenter `version` dans `fxmanifest.lua` et compléter `CHANGELOG.md` à chaque livraison.
- La CI (`.github/workflows/check.yml`) relance `./tools/check.sh` à chaque push : elle doit rester verte.

## Configuration
- `config/shared.lua` est envoyé aux clients : n'y mettre QUE ce dont le client a besoin.
  Tout seuil de sécurité, zone, réglage SQL ou staff va dans `config/server.lua`.
  Le test « config client sans section serveur » (tools/client_test.lua) le vérifie.
- Tout nouveau réglage s'ajoute aussi au schéma de `server/configcheck.lua` (type, bornes) ;
  `tools/config_test.lua` échoue sinon (« schéma complet »).

## Tests de scénario
- `tools/sim_test.lua` lance `tools/sim_tests/NN_*.lua` dans l'ordre, sur le même monde simulé.
  Un nouveau scénario va dans le fichier de son thème ; ce qui est partagé passe par `ctx`.
- Après une modification qui touche le streamer, la sauvegarde ou une boucle : `RESMON=1 ./tools/check.sh`
  et mettre à jour le tableau de docs/RESMON.md.

## Contraintes du projet
- Ressource privée, Qbox (qbx_core), ox_lib, oxmysql, Lua 5.4. Aucune autre dépendance sans accord.
- Ne jamais modifier les ressources externes : passer par un adaptateur `bridge/<catégorie>/<nom>/`.
- Aucun natif inventé : en cas de doute, `-- À VÉRIFIER` + entrée dans la checklist d'intégration du README.
- Ne jamais faire confiance à une valeur client pour une action qui touche le véhicule d'un AUTRE joueur
  (fourrière, suppression, remplacement) : la confirmer par un état serveur.
- Le propriétaire travaille depuis son téléphone : réponses courtes et structurées, détails dans les fichiers.
