# Journal des changements

Format : une section par version (voir `version` dans `fxmanifest.lua`).
Les versions suivent [SemVer](https://semver.org/lang/fr/) : majeure = changement incompatible
(config, base, exports), mineure = fonctionnalité, correctif = bug.

## 3.1.2 — 2026-12-03

### Corrigé
- Moteur enregistré **éteint** au despawn alors qu'il tournait : côté serveur, `GetIsVehicleEngineRunning`
  renvoie `1` (pas `true`), et la lecture `== true` (3.0.0) effaçait le flag moteur à chaque despawn.
- Carrosserie **écrasée** puis « réparée » : la réapplication donnait un choc par point déformé avec
  un rayon de 1000 ; chaque choc déformant tout le véhicule, 29 chocs donnaient 11,7 m pour 2,2 m visés
  (mesuré en jeu). Désormais un seul choc à la fois sur le point le plus en retard, puis nouvelle mesure
  (`maxPasses` = 30 chocs max, `damageMultiplier` 140 d'après la mesure ≈ 0,004 m par unité de force).
- Dégâts effacés peu à peu : une nouvelle mesure (après réapplication approximative) remplaçait la
  déformation enregistrée. Elle est maintenant **fusionnée** point par point (la plus forte des deux) ;
  seule une carrosserie réparée efface la déformation.
- Moteur laissé allumé retrouvé **éteint** au retour (l'état était bien enregistré) : il était rallumé
  alors que le véhicule était encore gelé, et pas maintenu. Il est maintenant rallumé après le dégel,
  avec `SetVehicleKeepEngineOnWhenAbandoned`, puis revérifié pendant 5 s tant que personne n'est au volant.
- Véhicule parfois **figé** au retour : la réapplication de la déformation le regelait localement, et
  seul l'acquittement serveur le dégelait. Le client le dégèle désormais lui-même dès sa position
  validée, et le dégèle aussi quand on prend le volant (acquittement perdu, migration). Le gel voulu par
  le staff est conservé : il est publié aux clients par la nouvelle statebag `qbxp:frozen`.

## 3.1.1 — 2026-12-03

### Corrigé
- Carrosserie **réparée** visuellement après s'être éloigné puis revenu : la déformation enregistrée
  était réappliquée sans aucun effet (0 m). Mesures en jeu (`/pdiagdeform`, Sultan) : `SetVehicleDamage`
  n'enfonce rien au point mesuré (× 1) ni avec un rayon de 0,6 ; il faut un choc **hors de la
  carrosserie** (point × 2) avec un **grand rayon** (1000) → 0,25 m au point visé.
  Nouveaux défauts : `Deformation.positionScale = 2.0` (nouveau réglage), `radius = 1000.0`,
  `maxPasses = 10`. Le véhicule, gelé par le serveur jusqu'à l'acquittement, est aussi dégelé
  localement pendant les passes puis regelé.
- Restart de la ressource : un véhicule rendu persistant en jeu (sortie de garage, `/persist`) n'avait
  pas la statebag `qbxp:ready` ; il était supprimé puis recréé au lieu d'être ré-adopté, avec une
  déformation réappliquée. `Persist.register` la pose désormais.

## 3.1.0 — 2026-12-03

### Modifié
- L'état d'un véhicule est conservé dans son intégralité, dégâts compris : `Policies.destroyed` et
  `Policies.water` passent de `'impound'` à **`'keep'`** par défaut. Une épave ou un véhicule coulé
  reste en place (et réapparaît tel quel après un despawn ou un restart) au lieu de partir en
  fourrière, d'où il ressortait dans son état du dernier rangement, donc « réparé ».
  `'impound'` / `'insurance'` / `'delete'` restent disponibles par config.
  Inchangé : l'abandon (`abandonDays = 7`, `abandonAction = 'impound'`).

- Notifications : nouvelle catégorie d'adaptateur `Config.Bridge.notify`. Par défaut `bluff_ui` : toutes
  les notifications (commandes, menus, fourrière, staff) passent par le bandeau de `bluff-ui`
  (export client `notifier`, event serveur `bluff-ui:notifier`), repli sur `lib.notify` si `bluff-ui`
  n'est pas démarrée. `ox_lib` garde l'ancien comportement. `notify` retiré de l'adaptateur framework.

### Corrigé
- Une épave réparée (mécano, `/fix`) restait marquée « détruit » (`/mesvehicules`, `/padmin`) :
  la marque est retirée au premier snapshot où ni le client ni le serveur ne la voient détruite.
- Simulation : `GetIsVehicleEngineRunning` lisait le champ de santé moteur de l'entité simulée
  (champ dédié `running`).

## 3.0.0 — 2026-12-03

Version majeure : la ressource est renommée (changement incompatible pour les ressources qui
appellent ses exports ou ses events, et pour les ACE / convars du `server.cfg`).

### Modifié (incompatible)
Renommage `qbx_persistence` → `bluff-persist` (convention `bluff-<nom>` du serveur BluffRP) :

| Élément | Avant | Après |
|---|---|---|
| Dossier / `name` du `fxmanifest.lua` | `qbx_persistence` | `bluff-persist` |
| Exports | `exports.qbx_persistence:IsPersistent(v)` | `exports['bluff-persist']:IsPersistent(v)` |
| Events réseau et callbacks | `qbx_persistence:server:*`, `qbx_persistence:client:*` | `bluff-persist:server:*`, `bluff-persist:client:*` |
| ACE staff | `qbx_persistence.staff` | `bluff-persist.staff` |
| Convar du webhook | `qbx_persistence_webhook` | `bluff_persist_webhook` |
| Préfixe des logs console | `[qbx_persistence]` | `[bluff-persist]` |

Le `-` impose la forme `exports['bluff-persist']` (`exports.bluff-persist` serait lu comme une soustraction).
Inchangé : tables SQL `persist_*` et migrations, statebags `persistentId`, `qbxp:ready`, `qbxp:inv`.
Une base remplie par `qbx_persistence` est reprise telle quelle.

Migration d'un serveur : remplacer le dossier, `ensure qbx_persistence` → `ensure bluff-persist`,
renommer l'ACE et la convar du webhook s'ils sont posés. Ne jamais faire tourner les deux en même
temps (mêmes tables : véhicules en double).

### Corrigé (constatés en jeu sur le serveur de test)
- Véhicule laissé **ouvert** retrouvé **fermé** au retour : l'entité recréée n'avait pas le statebag
  `doorslockstate` de qbx_vehiclekeys, qui la prenait pour un véhicule de PNJ et tirait son verrou au
  sort à la première approche (`spawnLockedIfParked`, 75 %). Le spawner pose désormais ce statebag
  (export `SetLockState`) avec l'état enregistré ; idem pour `/padmin` (verrou) et `/pspawn`.
  L'état enregistré est lu dans ce statebag (source de vérité de qbx_vehiclekeys), le natif
  `GetVehicleDoorLockStatus` restant le repli. Nouvelles fonctions de l'adaptateur clés :
  `setLocked(entity, locked)` et `isLocked(entity)`.
- Moteur laissé **allumé** retrouvé **éteint** après être sorti de la zone puis revenu :
  `Save.restoreEngineState` passe à **true** par défaut, et l'état du moteur est aussi relu côté
  serveur (`GetIsVehicleEngineRunning`) à chaque lecture d'état (despawn, arrêt) : un moteur
  laissé tournant sans conducteur est donc enregistré même sans snapshot client.
  Rappel : avec `getKeysWhenEngineIsRunning = true` (qbx_vehiclekeys), un joueur qui monte au volant
  d'un véhicule dont le moteur tourne en reçoit les clés.

## 2.2.2 — 2026-12-02

Constatés au premier test en jeu sur le serveur de test.

### Corrigé
- Clés : après un respawn (restart, retour à portée), le propriétaire n'avait plus les clés de son
  véhicule. Le spawner pose désormais la statebag serveur non répliquée `vehicleid` sur un véhicule
  possédé (respawn, et ré-adoption au restart de la ressource), comme qbx_garages : qbx_vehiclekeys
  en déduit le propriétaire (statebag `owner`) et lui rend l'accès, même s'il se connecte après le
  respawn. Jamais posée sur un véhicule staff.
  Sans effet sur l'anti-doublon : l'entité est créée par le serveur, pour ce véhicule précis.
- `SCRIPT ERROR: native GET_ENTITY_TYPE: Tried to access invalid entity` dans `server/antidupe.lua` :
  `entityCreated` peut arriver pour une entité déjà supprimée (fréquent à la connexion d'un joueur).
  Contrôle `DoesEntityExist` ajouté avant `GetEntityType`.

### Modifié
- Rayons par défaut : apparition `Streaming.spawnRadius` 150 → **300 m**, disparition `despawnRadius`
  200 → **350 m**, `Chunks.size` 250 → **350 m** (doit rester ≥ `despawnRadius`). À 150 m, les véhicules
  garés apparaissaient visiblement en approchant (GTA affiche les véhicules bien plus loin) ; validé
  en jeu sur le serveur de test. Plus d'entités en jeu autour de chaque joueur, toujours bornées par
  `maxPerPlayer` (80) et `maxSpawned` (350).
  Mise à jour d'un serveur existant : au premier démarrage, le chunk de chaque véhicule est recalculé
  et réécrit une fois en base (déjà géré par `server/main.lua`) ; pic ponctuel attendu (≈ 8 ms simulés
  pour 5 000 véhicules), puis aucun surcoût.

### Tests
- `tools/test_pure.lua` et `tools/sim_test.lua` : rayons et taille de chunk pour lesquels les scénarios sont
  écrits fixés dans les tests (ils dépendaient des valeurs par défaut de la config).
- `tools/resmon_sim.lua` : chunk des véhicules générés calculé avec `Chunks.size` (250 codé en dur : avec
  une autre taille, la mesure comptait la réécriture ponctuelle des chunks comme un coût permanent).
  Nouveaux rayons vs anciens, même machine : repos et action équivalents ; « stress » (64 joueurs en
  mouvement) ≈ 800 natifs/s au lieu de ≈ 1 120 (chunks plus grands, moins de changements de chunk).
- `tools/sim_tests/09_correctifs_2_2_2.lua` (10 tests) : `entityCreated` sur une entité disparue avec un
  `GetEntityType` strict comme le vrai natif (le natif simulé renvoyait 0 et masquait le bug) ;
  `vehicleid` posé au respawn et à la ré-adoption d'un véhicule possédé, absent pour un véhicule staff.
- Resmon simulé : aucune différence sur les scénarios repos/action ; scénario « stress » +3 % de
  natifs (une statebag par respawn de véhicule possédé). Le tableau de docs/RESMON.md n'est pas
  remplacé : mesures relevées sur une autre machine (VPS plus lent, temps non comparables).

## 2.2.1 — 2026-12-02

### Corrigé
- Côté client, tout le code plantait au chargement (`attempt to index a nil value (global 'os')`
  dans `shared/utils.lua`) : le Lua client de FiveM ne fournit pas la bibliothèque `os`.
  `U.nowMs` se replie désormais sur `GetGameTimer()` quand `os` est absent ; côté serveur, rien ne change.
  Constaté au premier test en jeu sur le serveur de test.

### Tests
- `tools/client_test.lua` : rechargement des modules client sans `os`, comme en jeu (2 tests).
  La simulation client fournissait `os`, ce qui masquait le bug.

## 2.2.0 — 2026-12-02

Axes d'amélioration restants après l'audit v2.

### Ajouté
- Validation complète de la configuration au démarrage (`server/configcheck.lua`) : types, bornes,
  valeurs permises, cohérences, clés inconnues. Configuration invalide → toutes les erreurs listées,
  ressource inactive (`GetStatus().error`). Tests : `tools/config_test.lua` (33).
- Test du plafond global : joueurs bloqués ré-évalués dès qu'une place se libère.

### Corrigé
- Course anti-doublon : un véhicule sorti du garage (origine prouvée) dans la seconde où le streamer
  faisait apparaître sa copie persistante était supprimé par le balayage. Le véhicule du garage gagne
  désormais (copie persistante de moins de 15 s).
- Tests de scénario instables (découpage du streamer calé sur le temps CPU réel) : l'horloge suit le
  temps virtuel dans `tools/sim_test.lua` ; 10 exécutions sur 10 identiques.

### Performances (resmon simulé, docs/RESMON.md)
- Serveur au repos dans la cible : pire seconde 0,004 avec 64 joueurs (avant 0,010 à 0,016) et avec
  trafic (avant 0,013 à 0,021) ; serveur vide 0,003 (avant 0,009).
  - plafond global atteint : plus de tri de candidats inutile ;
  - balayage anti-doublon limité aux plaques non persistantes suivies ;
  - reconstruction de l'index anti-doublon toutes les 10 min, très étalée (et sans perdre les
    véhicules créés pendant la reconstruction) ;
  - vérification d'abandon plus étalée ; tranches du streamer plus fines (`sliceBudgetMs` 0.04).
- Simulateur resmon reproductible : meilleur temps de 3 exécutions réparti par comptage
  d'instructions (les pointes aléatoires de la machine ne faussent plus la « pire seconde ») ;
  scénario de stress classé à part, toujours mesuré.

### Modifié
- `tools/sim_test.lua` découpé en 9 fichiers thématiques (`tools/sim_tests/`), même monde simulé.
- La validation ad hoc des actions de `Policies` est remplacée par la validation globale.

## 2.1.0 — 2026-12-02

Corrections de l'audit v2 (relecture approfondie) et vérifications supplémentaires.

### Sécurité
- Anti-doublon : un véhicule persistant **en jeu** n'est plus jamais remplacé (ni par le balayage
  périodique, ni par `candidate`, ni par un export). Toute copie est supprimée (`AntiDupe.duplicates`).
- Reprise d'un véhicule « en données » seulement avec une **preuve d'origine** : entité créée par le
  serveur portant la statebag serveur `vehicleid` de qbx_garages (`AntiDupe.requireGarageProof`).
  La protection ne dépend plus d'un natif non vérifié.
- Copie d'un véhicule staff : contrôle de modèle (autre modèle refusé).
- Politique « eau » / « détruit » : rien n'est appliqué si l'entité a disparu pendant le délai.
- Correction de position : écart vertical limité à 50 m.
- Candidat issu du trafic PNJ : ignoré sans requête SQL.

### Robustesse
- Aucun point d'entrée (events, callbacks, exports, commandes) ne travaille avant la fin du
  démarrage (`not_ready`).
- Arrêt pendant un flush : les écritures en cours sont suivies (`inflight`) et renvoyées par le
  flush d'arrêt ; une erreur Lua pendant un flush restaure les changements.
- txAdmin `serverShuttingDown` : envoi immédiat si un flush est déjà en cours.
- Position invalide jamais envoyée à SQL (métadonnées écartées + alerte `save:invalid`).
- Ré-adoption au démarrage : véhicule dégelé ; une entité dont les props n'ont jamais été
  appliquées est supprimée puis recréée proprement ; une entité déjà suivie n'est jamais supprimée.
- File de snapshots : 10 en file max par joueur, débit relevé à 6/s au-delà de 40 en file,
  attente mesurée (`/pprofile`, `GetStatus().snapshotWaitMs`).

### Ajouté
- Autodiagnostic `server/diagnostics.lua` : `/pcheck` et export `SelfCheck()` (index, compteurs,
  entités, statebags, positions, sauvegarde).
- `tools/static_check.lua` (dans `check.sh`) : clés de config lues existantes (client : config
  partagée seulement), garde `ready` + rate limit sur chaque event réseau, motifs interdits.
- Tests : fuzz réseau (3 000 envois), points d'entrée avant démarrage, arrêt / erreur pendant un
  flush, ré-adoption, équité de la file, copies en jeu / en données / staff, autodiagnostic après
  chaque groupe de scénarios ; SQL : vraie erreur SQL isolée dans un lot.

### Modifié
- `AntiDupe.clientCopies` (2.0.0) remplacé par `AntiDupe.duplicates` et `AntiDupe.requireGarageProof`.
- `shared/locale.lua` : fonction interne renommée (ne masque plus `load`).

## 2.0.0 — 2026-12-02

Commit `d3b95e5` : son message n'annonce que la documentation, mais il contient tout le code de
cette version (note git ajoutée sur le commit, historique non réécrit).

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
