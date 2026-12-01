# qbx_persistence

Persistance des véhicules pour serveur FiveM **Qbox**. Les véhicules personnels laissés dans le monde et les véhicules staff persistants restent **exactement à leur place, dans leur état** (mods, couleurs, usure, carburant, verrouillage, déformation), **y compris après un restart serveur**.

Un véhicule persistant n'existe comme **entité** que près d'un joueur. Le reste du temps, il n'existe qu'en **données** (RAM serveur + base). Le streaming se fait par chunks, avec une file de spawn à budget.

- Plan d'architecture : [`docs/PLAN.md`](docs/PLAN.md)
- Checklists de tests en jeu (toutes phases) : [`TESTS.md`](TESTS.md)

---

## Sommaire
1. [Fonctionnalités](#1-fonctionnalités)
2. [Dépendances](#2-dépendances)
3. [Installation](#3-installation)
4. [Configuration](#4-configuration)
5. [Commandes](#5-commandes)
6. [Exports](#6-exports)
7. [Fonctionnement](#7-fonctionnement)
8. [Performances et profiling](#8-performances-et-profiling)
9. [Sécurité](#9-sécurité)
10. [Limites connues](#10-limites-connues)
11. [Choix et hypothèses](#11-choix-et-hypothèses)
12. [Checklist d'intégration](#12-checklist-dintégration)
13. [Développement](#13-développement)
14. [Dépannage](#14-dépannage)

---

## 1. Fonctionnalités

**Persistance**
- Véhicules perso rendus persistants **automatiquement** quand le conducteur descend (véhicule possédé, état « sorti »).
- Véhicules staff : `/persist`, `/unpersist`, `/pspawn` (option « persistant »), export `SetPersistent`.
- État complet : position + cap + routing bucket, `lib.getVehicleProperties` (mods, couleurs, néons, extras, livery, vitres teintées, plaque…), santés moteur/carrosserie/réservoir, portes/vitres/pneus, **déformation**, carburant (ox_fuel), verrouillage, moteur, kilométrage (adaptateur).

**Performance**
- Grille de chunks (250 m par défaut). Au démarrage, seules les métadonnées légères sont chargées. Les props sont chargées à la demande, avec un cache LRU.
- Spawn serveur, envoi des props **au seul propriétaire réseau**. Une file à priorité (plus proches d'abord) limite le nombre de spawns par passage. Plafond global et plafond par joueur. Hystérésis entre le rayon de spawn et le rayon de despawn.
- Sauvegarde write-behind : bits « sales », delta par hash, flush par lots en transaction.

**Gestion du monde**
- Synchronisation avec les garages (qbx_garages) : un véhicule ne peut pas être à la fois rangé et dans le monde. Protection anti-dupe.
- Politiques configurables : véhicule détruit, véhicule dans l'eau, abandon après N jours, suppression par un script tiers.
- Au respawn, un véhicule sous la map ou dans l'eau est replacé en lieu sûr.
- **Exclusions** (shells de logement, intérieurs) par routing bucket, plage de buckets et zones (altitude, boîte, sphère) : aucun véhicule n'y est persistant.

**UX**
- Joueur : menu « Mes véhicules » (état, distance, point GPS) et notifications.
- Staff : panneau `/padmin`, `/pspawn`, overlay `/pdebug`, `/pprofile`, test de charge `/ploadtest`.

---

## 2. Dépendances

| Ressource | Rôle | Obligatoire |
|---|---|---|
| FXServer **récent** + OneSync (Infinity) | `CreateVehicleServerSetter`, `SetEntityOrphanMode` | oui |
| `ox_lib` | callbacks, menus, cache, logger | oui |
| `oxmysql` (MariaDB 10.6+) | base de données | oui |
| `qbx_core` | joueurs, table des véhicules | oui |
| `qbx_vehicles` / `qbx_garages` | véhicules possédés, état garage | via adaptateur `garage` |
| `qbx_vehiclekeys` | clés | via adaptateur `keys` (optionnel) |
| `ox_fuel` | carburant (statebag `fuel`) | via adaptateur `fuel` |

Aucune modification des ressources Qbox n'est nécessaire.

---

## 3. Installation

1. Copier le dépôt dans `resources/[qbx]/qbx_persistence`. Le dossier **doit** s'appeler `qbx_persistence`, sinon un avertissement s'affiche au démarrage.
2. Dans `server.cfg`, **après** ox_lib, oxmysql, qbx_core, qbx_vehicles, qbx_garages, qbx_vehiclekeys et ox_fuel :
   ```cfg
   ensure qbx_persistence

   # Optionnel : webhook Discord pour les logs staff/sécurité.
   # Utiliser « set », PAS « setr » : l'URL ne doit pas être envoyée aux clients.
   set qbx_persistence_webhook "https://discord.com/api/webhooks/..."
   ```
3. Base de données : les tables sont créées et mises à jour automatiquement au démarrage (`Database.autoInstall = true`), via les migrations versionnées de `sql/migrations/` (suivies dans la table `persist_schema`). Sans ce réglage, importer les fichiers de `sql/migrations/` dans l'ordre.
   Optionnel : `sql/optional_fk.sql` ajoute une clé étrangère `ON DELETE CASCADE` vers `player_vehicles`.
4. Permissions : les commandes staff sont réservées au groupe ACE `Permissions.group` (`group.admin` par défaut). La ressource accorde à ce groupe l'ACE `qbx_persistence.staff`, vérifiée par chaque callback staff.
5. Vérifier la [checklist d'intégration](#12-checklist-dintégration), puis dérouler [`TESTS.md`](TESTS.md) avec `Debug = true`.

---

## 4. Configuration

Tout se règle dans **`config.lua`**, entièrement commenté en français. Ce fichier est partagé avec les clients : n'y mettez aucun secret.

| Section | Contenu |
|---|---|
| `Debug`, `Locale` | logs détaillés ; langue `fr` / `en` / `auto` |
| `Bridge` | adaptateur choisi par catégorie (framework, garage, clés, carburant, kilométrage, logs) |
| `Garage` | table/colonnes de `player_vehicles`, valeurs de `state`, garage fourrière, cache d'état |
| `Keys`, `Database` | remise des clés au respawn ; installation auto des tables |
| `Chunks` | taille des chunks, grille fine (cellules de 50 m) pour l'évaluation des joueurs en mouvement |
| `Streaming` | rayons de spawn/despawn, intervalles, budgets, plafonds, timeouts |
| `Save` | auto-persistance, intervalle de flush, déclencheurs client |
| `Deformation` | grille d'échantillonnage, compression, réglages de réapplication |
| `AntiDupe` | types de population ignorés par le suivi des plaques (trafic PNJ) |
| `Exclusions` | buckets, plages de buckets et zones (altitude, boîte, sphère) sans persistance : shells, intérieurs |
| `Policies` | détruit / eau / abandon / suppression externe, prix fourrière |
| `Cache` | taille du cache LRU des données lourdes |
| `Security` | distances, taille max des props, rate limits, seuil d'alerte |
| `Permissions`, `Commands`, `Admin`, `LoadTest`, `Logs` | ACE, noms des commandes, panneau, test de charge, webhook |

**Réglages courants**
- Spawn plus tôt ou plus tard : `Streaming.spawnRadius` et `despawnRadius`. Gardez au moins 30–50 m d'écart, et `Chunks.size >= despawnRadius`.
- Moins de charge serveur : augmenter `Streaming.tickInterval` (2000), réduire `maxSpawned` et `maxPerPlayer`.
- Moins d'écritures en base : augmenter `Save.flushInterval`. En contrepartie, plus de données en attente en cas de crash brutal.

---

## 5. Commandes

| Commande | Qui | Effet |
|---|---|---|
| `/mesvehicules` | joueur | menu « Mes véhicules » (touche optionnelle `Commands.myVehiclesKey`) |
| `/persist` | staff | rend persistant le véhicule actuel (lié au propriétaire s'il est possédé) |
| `/unpersist` | staff | retire la persistance du véhicule actuel (l'entité reste) |
| `/pspawn` | staff | spawn : modèle, type, persistant, verrouillé, gelé, invincible |
| `/padmin` | staff | panneau : véhicules du chunk ou des 9 chunks, TP, GPS, gel, verrou, fourrière, retrait, suppression |
| `/pdebug` | staff | overlay : bordures de chunk, état de chaque véhicule, compteurs |
| `/pprofile` | staff / console | statistiques (entités, file, véhicules à sauver, durée du dernier flush, cache…) |
| `/ploadtest <n>` / `clear` | staff | génère *n* véhicules de test autour de soi / les supprime |

Toutes les actions staff sont journalisées (`lib.logger`, console, webhook Discord optionnel).

---

## 6. Exports

### Serveur
```lua
-- Le véhicule (handle d'entité serveur) est-il persistant ?
local ok, id = exports.qbx_persistence:IsPersistent(vehicle)

-- Rendre persistant / retirer. BLOQUANT (accès base) : appeler depuis un thread.
-- opts (création seulement) : { frozen = bool, invincible = bool }
local ok, idOrErr = exports.qbx_persistence:SetPersistent(vehicle, true, { frozen = false })
local ok, id      = exports.qbx_persistence:SetPersistent(vehicle, false)

-- Véhicules persistants d'un joueur (résumés : id, plate, model, x, y, z, state 'live'|'data', destroyed…)
local list = exports.qbx_persistence:GetPersistentVehicles(citizenid)

-- Sauvegarde immédiate d'un véhicule (snapshot du propriétaire s'il est en jeu). BLOQUANT.
local saved = exports.qbx_persistence:ForceSave(persistentId)

-- Résumé d'un véhicule
local rec = exports.qbx_persistence:GetRecord(persistentId)
```
Codes d'erreur de `SetPersistent` : `invalid_entity`, `already_persistent`, `excluded_zone`, `invalid_plate`, `busy`, `plate_conflict`, `model_mismatch`, `db_error`, `not_persistent`, `error`.

### Client
```lua
local persistent = exports.qbx_persistence:IsPersistent(vehicle) -- lit la statebag persistentId
```

### Statebags d'entité (lecture seule pour les autres ressources)
`persistentId` (int), `qbxp:ready` (props appliquées), `qbxp:inv` (invincible).

---

## 7. Fonctionnement

```
Démarrage : SELECT léger (persist_vehicles) → Store en RAM → réconciliation garage + zones exclues → adoption des entités existantes
Streamer (1,5 s) : positions joueurs → index par chunk → joueurs qui ont bougé : candidats → file (tas min)
File (100 ms) : budget de N spawns → vérifs anti-dupe → CreateVehicleServerSetter → props envoyées au propriétaire → ack
Despawn : entités en jeu sans joueur à moins de despawnRadius → snapshot → DeleteEntity → « en données »
Exclusions : véhicule en jeu entré dans un bucket/une zone exclu(e) → persistance retirée (entité conservée)
Sauvegarde : snapshots (sortie, moteur coupé, dégâts, poussé, despawn) → delta → bits sales → flush groupé (30 s)
Arrêts : onResourceStop, restart planifié txAdmin (T-60 s), arrêt txAdmin → flush
```

**Tables**
- `persist_vehicles` : métadonnées légères, la seule table lue au démarrage. Index sur `(chunk_x, chunk_y)`, `plate` (unique), `vehicle_id` (unique), `citizenid`.
- `persist_vehicle_props` : props en JSON canonique, lues au spawn.
- `persist_vehicle_deformation` : une ligne seulement si le véhicule est déformé.

**Fichiers**

| Dossier | Contenu |
|---|---|
| `server/` | `main` (démarrage, arrêts), `store` (RAM, index), `db` (requêtes, migrations), `streamer` (spawn / despawn), `proximity` (joueurs), `spawner`, `antidupe`, `saver` (write-behind), `snapshots` (état client), `persist`, `security`, `net` (seuls events réseau), `exclusions`, `policies`, `player` (menu + exports), `admin`, `commands`, `loadtest` |
| `client/` | `apply`, `snapshot`, `deformation`, `menus`, `debug`, `main` |
| `bridge/` | un adaptateur par ressource externe (`<catégorie>/<nom>/server.lua` et `client.lua`) |
| `shared/` | utilitaires (chunks, JSON canonique), locales |

**Écrire un adaptateur** : créer `bridge/<catégorie>/<nom>/server.lua` (et `client.lua` pour `fuel` et `mileage`) avec la même interface que l'adaptateur existant (documentée en tête de chaque fichier), puis mettre `Config.Bridge.<catégorie> = '<nom>'`.

---

## 8. Performances et profiling

**Cibles** : `0.00` au repos et pics ≤ `0.02` lors des actions (resmon). Le détail des mesures, la méthode et les contreparties sont dans [`docs/RESMON.md`](docs/RESMON.md).

**Résultats du simulateur** (`lua5.4 tools/resmon_sim.lua`, ms par image) :
- **Client**
  - au repos : `0.000` (aucune tâche active) ;
  - actions (parking, déformation, sortie de véhicule, fusillade) : ≤ 0,017.
- **Serveur**
  - au repos avec 64 joueurs : 0,003 en moyenne ;
  - actions courantes : ≤ 0,02 environ ;
  - stress (64 conducteurs en permanence dans des zones denses) : environ 0,04–0,08.

**Principes**
- Côté client, aucune tâche permanente. La boucle de 1 s ne tourne que quand on conduit un véhicule persistant, et la boucle d'affichage seulement quand l'overlay est actif.
- Un snapshot inchangé est reconnu par une empreinte rapide et ne coûte presque rien. Les snapshots modifiés passent par une file cadencée.
- Le snapshot au despawn et au restart n'est demandé que pour les véhicules **utilisés** depuis le dernier.
- Les véhicules garés sont relus par tranches (1 natif, un tick sur 8). Les distances ne sont recalculées que si quelqu'un a bougé.
- Le tick du streamer est découpé en tranches réparties sur l'intervalle : pas de pic visible.
- Les spawns sont limités à 8/s par joueur. Les sauvegardes sont groupées et découpées.

**`/pprofile`** affiche :
- nombre de records, entités en jeu, file de spawn (et pic), spawns en cours ;
- durée du dernier tick et du pire tick, **temps moyen par phase** (joueurs, spawn, véhicules en jeu, anti-dupe), véhicules en mouvement ;
- file des snapshots modifiés, snapshots traités par le chemin rapide ;
- véhicules à sauver, durée et taille du dernier flush, flushs et échecs ;
- cache LRU, spawns, échecs et despawns, rate limits, rejets, alertes, politiques appliquées.

---

## 9. Sécurité

- **Serveur autoritaire.** Seuls 3 events réseau existent (`server:snapshot`, `server:applied`, `server:candidate`). Aucun ne permet de spawner, déplacer ou supprimer un véhicule. Les callbacks staff revérifient l'ACE à chaque appel.
- **Validation** : netId, `persistentId` (statebag ↔ index serveur), émetteur propriétaire réseau ou conducteur, distance, plaque et modèle (comparés au record **et** à l'entité réelle), jeton d'application, correction de position limitée à 50 m.
- **Assainissement des props** : liste blanche typée et bornée (mods −1..255, couleurs, santés −4000..1000, carburant, extras, vitres/portes/pneus…). Les clés inconnues ne sont gardées que si ce sont de petits scalaires. Taille JSON maximale de 16 Ko. Les déformations sont validées strictement (grille, index, bornes, taille).
- **Rate limiting** par seau à jetons, par joueur et par point d'entrée. Au-delà de 10 rejets en 5 minutes, une alerte est émise (log + webhook).
- **Anti-dupe** :
  - l'état garage est revérifié avant chaque spawn ;
  - un véhicule rangé ou en fourrière perd sa persistance ;
  - si un véhicule non persistant portant la même plaque est déjà en jeu, la copie la plus récente gagne et l'autre est supprimée ;
  - une plaque clonée sur un autre modèle est refusée.
- **Incohérences** journalisées : plaque modifiée, modèle différent, véhicule téléporté (plus de 250 m en un tick).

---

## 10. Limites connues

- **Déformation approximative.** Il n'existe aucun natif pour lire ou écrire la déformation. On l'échantillonne sur une grille (90 points par défaut), puis on la ré-applique avec `SetVehicleDamage` en plusieurs passes. Le résultat est proche, mais ce n'est pas une copie exacte :
  - on ne peut imposer ni la direction ni la forme ;
  - le rendu dépend du modèle ;
  - les réglages `damageMultiplier` et `radius` sont à ajuster en jeu.

  `SetVehicleDamage` peut aussi casser des éléments. On ré-applique ensuite l'usure enregistrée, mais une vitre cassée par la réapplication ne peut pas être réparée sans tout réparer. Pour éviter une dérive à chaque respawn, la déformation n'est re-mesurée qu'après de **nouveaux** dégâts.
- **Pop-in.** Les véhicules apparaissent à `spawnRadius` (150 m) quand on approche normalement. Après une téléportation, une connexion ou la libération d'un plafond, les véhicules proches apparaissent immédiatement : c'est inévitable, mais les plus proches passent en premier.
- **Plafonds.** Une fois `maxSpawned` atteint, un véhicule plus proche n'en remplace pas un plus éloigné déjà en jeu : il attend une place libre.
- **Invincibilité.** Elle est appliquée localement par chaque client via la statebag `qbxp:inv`. Comportement à confirmer lors d'une migration de propriétaire réseau.
- **Eau.** L'immersion est rapportée par le client (le serveur ne peut pas la mesurer). Un client malveillant propriétaire du véhicule pourrait déclencher la politique « eau » sur ce véhicule. « Détruit », en revanche, est confirmé par l'état serveur.
- **Crash brutal du serveur** (sans arrêt propre) : on perd au plus `Save.flushInterval` secondes de changements, plus les snapshots modifiés encore dans la file cadencée.
- **Lissage de la charge** (voir docs/RESMON.md) :
  - un parking dense se remplit à 8 véhicules/s par joueur ;
  - un véhicule garé peut rester en jeu ~12 s de plus après le départ des joueurs ;
  - les snapshots modifiés en rafale sont écrits à 2/s.
- **Physique à distance.** Un véhicule en jeu dont le propriétaire réseau est loin peut, dans de rares cas OneSync, tomber si la collision n'est pas chargée chez ce client. Le dégel n'a lieu qu'une fois la collision chargée chez le propriétaire qui applique les props.

---

## 11. Choix et hypothèses

| Sujet | Choix | Pourquoi |
|---|---|---|
| Stockage | Tables dédiées liées à `player_vehicles.id` | zéro modification Qbox, écritures fréquentes sans conflit avec qbx_garages, véhicules staff sans propriétaire |
| Propriété / état garage | Lus dans `player_vehicles` (source Qbox) | une seule vérité pour out/garaged/impounded |
| Accès `player_vehicles` | SQL paramétré, noms de table/colonnes en config | signatures des exports qbx_vehicles variables selon les versions |
| Application des props | Event ciblé au **seul propriétaire réseau** + ack à jeton | même mécanisme que Qbox (le propriétaire applique), sans diffuser de grosses données à tous via statebag |
| Statebags | `persistentId`, `qbxp:ready`, `qbxp:inv` | minimales |
| Gel au spawn | Gel jusqu'à l'ack | évite la chute sous la map si la collision n'est pas chargée |
| Delta | JSON canonique (clés triées) + `GetHashKey` | `json.encode` ne garantit pas l'ordre des clés |
| Requêtes | Paramétrées (`?`) via oxmysql ; flush en `MySQL.transaction` | pas d'injection, atomicité des lots |
| Locales | JSON dans `locales/`, chargeur interne | `Config.Locale = 'fr'` impose le français indépendamment de la convar globale `ox:locale` |
| Auto-persistance | Quand le conducteur descend d'un véhicule possédé « sorti » | aucune modification de qbx_garages |
| Suppression externe (`/dv`…) | Réapparition (`Policies.externalDelete = 'respawn'`) | seuls `/unpersist`, le garage ou la fourrière retirent la persistance |
| Détruit / eau | Fourrière (500 $) après 30 s | validé en phase 1 |
| Abandon | 7 jours, fourrière ; véhicules staff exclus | validé en phase 1 |
| Véhicules staff + fourrière | Suppression de la persistance | pas de ligne `player_vehicles` |
| `last_interaction` | Mis à jour quand le conducteur descend ou coupe le moteur | « interaction » = usage réel |
| Webhook | Convar serveur `set` | `config.lua` est envoyé aux clients |
| Permissions | `lib.addCommand restricted` + ACE `qbx_persistence.staff` | ACE natif, compatible avec les permissions Qbox |
| Hash de modèle | Normalisé en entier signé 32 bits | les natifs peuvent renvoyer la forme signée ou non signée |
| Ressource | À la racine du dépôt | validé en phase 1 |
| Trafic PNJ | Jamais persistant automatiquement ; plaques non suivies par l'anti-doublon (types de population 1–5) | un véhicule du trafic n'est jamais un véhicule de garage ; évite des centaines de lectures par minute |
| Shells / intérieurs | Exclus de la persistance (buckets + zones) ; le garage du shell est géré par le script de logement comme un garage classique | un shell n'existe que quand quelqu'un est dedans et son sol n'est pas vu comme le sol de la map : y persister des véhicules les ferait tomber ou les déplacerait |

---

## 12. Checklist d'intégration

À vérifier sur le vrai serveur (les points `À VÉRIFIER` du code sont repris ici) :

**Environnement**
- [ ] Version d'artifact FXServer avec `SetEntityOrphanMode` et `CreateVehicleServerSetter` (récente), OneSync Infinity actif.
- [ ] `oxmysql` connecté à MariaDB 10.6+. Le compte SQL peut faire `CREATE TABLE`, sinon importer `sql/migrations/` dans l'ordre.
- [ ] Ordre des `ensure` respecté.

**qbx_vehicles / qbx_garages** (`Config.Garage`)
- [ ] Nom de table `player_vehicles` et colonnes `id`, `citizenid`, `plate`, `vehicle`, `state`, `garage`, `depotprice`.
- [ ] Valeurs de `state` : 0 = sorti, 1 = rangé, 2 = fourrière (enum `VehicleState` de qbx_garages).
- [ ] Nom du garage fourrière (`impoundGarage = 'impoundlot'`) : il doit exister dans la config de qbx_garages.
- [ ] Ordre « ranger » de qbx_garages : la base est mise à jour **au plus 3 s** après la suppression de l'entité (délai de vérification). Sinon, augmenter `Policies.externalCheckDelay`.
- [ ] Une sortie de garage ou de fourrière d'un véhicule « sorti » mais absent du monde déclenche bien le log `anti-dupe … persistance transférée`, sans doublon.

**qbx_core**
- [ ] `exports.qbx_core:GetVehiclesByHash()` renvoie des entrées avec `model` et `type`. Sinon, `GetVehicleType` serveur sert de repli.
- [ ] `GetPlayer(src).PlayerData.citizenid` et `GetPlayerByCitizenId`.

**Clés / carburant**
- [ ] qbx_vehiclekeys : le propriétaire peut ouvrir et démarrer son véhicule après un respawn. Sinon, `Keys.giveToOwnerOnSpawn = true` et vérifier la signature `GiveKeys(source, vehicle, skipNotification)`.
- [ ] ox_fuel : le niveau est conservé (statebag `fuel`).

**Natifs serveur**
- [ ] `NetworkGetEntityOwner` sans propriétaire (−1 ou 0 : les deux sont gérés).
- [ ] `GetVehicleType` serveur sur une entité existante (chaîne `automobile`, `bike`…).
- [ ] Épave : `GetVehicleEngineHealth` ≈ −4000 ou `GetEntityHealth` = 0 côté serveur après une explosion.
- [ ] `CreateVehicleServerSetter` avec un modèle inexistant : le client filtre déjà avec `IsModelInCdimage`.
- [ ] `GetEntityPopulationType` côté serveur : le trafic PNJ doit renvoyer 1 à 5, les véhicules de scripts (garages) 7.
  Vérifier avec `/pprofile` → « véhicules PNJ ignorés (anti-dupe) » qui augmente avec le trafic.
  En cas de doute : `AntiDupe.ignorePopulationTypes = {}` (tout suivre, comportement d'origine).

**Arrêts**
- [ ] `stop qbx_persistence` : les requêtes envoyées à oxmysql pendant l'arrêt sont exécutées (sinon, s'appuyer sur les flushs txAdmin et `flushInterval`).
- [ ] Les events txAdmin `txAdmin:events:scheduledRestart` et `serverShuttingDown` sont bien reçus.

**Shells / logements**
- [ ] Où le script de logement crée ses shells (altitude, coordonnées) et dans quels routing buckets : remplir `Config.Exclusions`.
- [ ] Le garage du shell passe le véhicule à l'état « rangé » (ou équivalent) en base quand on le gare.
- [ ] Une zone d'altitude seule (`minZ`) ne gêne pas les hélicoptères et avions persistants.

**Réglages en jeu**
- [ ] `Deformation.damageMultiplier` et `radius` (TESTS.md §5.4).
- [ ] `Streaming.spawnRadius` et `despawnRadius` selon la densité de la map et la distance de culling OneSync.
- [ ] `resmon` en charge (TESTS.md §3.1).

---

## 13. Développement

```bash
./tools/check.sh   # à lancer avant chaque commit : tout doit afficher OK
```

| Étape | Fichier | Ce qui est vérifié |
|---|---|---|
| Syntaxe | `luac5.4 -p` | tous les fichiers Lua |
| Lint | `luacheck` + `.luacheckrc` | variables, portée ; chaque natif utilisé est listé après relecture, un natif inconnu ou mal orthographié déclenche un avertissement |
| Cohérence | `tools/check.sh` | locales FR/EN identiques et complètes, events/callbacks émis ↔ enregistrés |
| Unitaires | `tools/test_pure.lua` | chunks, hash, JSON canonique, empreinte rapide, index spatial, compteurs par chunk, LRU (29 tests) |
| Serveur simulé | `tools/sim_test.lua` | streaming, file, plafonds, hystérésis, anti-dupe, write-behind, snapshot de despawn, lissage des snapshots, sécurité, politiques, exclusions, exports (109 scénarios, dont la cohérence des index et /pprofile) |
| Client simulé | `tools/client_test.lua` | application des props, position (sous la map / eau / pont), déformation (format compatible avec le validateur serveur, réapplication), snapshots (sortie, moteur, dégâts, demande), menus, overlay, aucun thread au repos (49 tests) |
| Resmon simulé | `tools/resmon_sim.lua` | coût CPU par image dans 13 scénarios serveur/client, comparé aux cibles (voir docs/RESMON.md). Lancé par `RESMON=1 ./tools/check.sh` (≈ 5 min) |
| Fuzz | `tools/fuzz_test.lua [graine]` | JSON canonique (aller-retour, ordre des clés), assainissement des props et de la déformation sur des milliers d'entrées aléatoires et hostiles (5 graines) |
| SQL réel | `tools/db_test.lua` | requêtes réelles contre MariaDB : installation idempotente, index, lots, rollback, adaptateur garage sur le schéma `player_vehicles` de qbx_vehicles, clé étrangère optionnelle, injection (46 tests). Ignoré si aucun MariaDB local ; utilise une base dont le nom contient `test` |

**Vérification automatique** : `.github/workflows/check.yml` lance `./tools/check.sh` à chaque push (avec une base MariaDB de test). Un push qui casse un test apparaît en rouge sur GitHub.

**Versions** : `version` dans `fxmanifest.lua` (SemVer) et [`CHANGELOG.md`](CHANGELOG.md) pour chaque version.

**Bonnes pratiques FiveM / Lua appliquées**
- Lua 5.4 et `use_experimental_fxv2_oal`. Modules chargés par `require` (convention Qbox), aucune variable globale (vérifié par luacheck).
- Un module par responsabilité. Ressources externes isolées dans `bridge/`, aucune modification de Qbox.
- Côté client, aucune tâche permanente. Les boucles de fond sont protégées (`U.every`) : une erreur est journalisée sans arrêter la tâche.
- Gros envois réseau en événement latent (`TriggerLatentClientEvent`). Les props ne sont envoyées qu'au propriétaire réseau, jamais diffusées par statebag.
- Serveur autoritaire : seuls 3 events réseau, validés et limités en débit. Permissions ACE, requêtes SQL paramétrées.
- Tables indexées par joueur ou par entité nettoyées à la déconnexion ou à la suppression (pas de fuite mémoire).
- Pas de parcours de tous les véhicules dans les chemins fréquents : index par chunk, par propriétaire et par plaque.
- Schéma SQL versionné (`sql/migrations/`), config entièrement commentée, aucun secret dans les fichiers partagés.

- `tools/sim/runtime.lua` simule le runtime FiveM (threads, temps virtuel, entités, propriétaire réseau = joueur le plus proche, statebags, oxmysql, ox_lib). Ce n'est **pas** une émulation de GTA/OneSync : il vérifie la logique. Le rendu, la physique et les vrais natifs restent couverts par [`TESTS.md`](TESTS.md).

---

## 14. Dépannage

| Symptôme | Piste |
|---|---|
| Rien ne réapparaît | `Debug = true` ; vérifier `N véhicule(s) persistant(s) chargé(s)` au démarrage ; `/pdebug` pour voir les états |
| `apply … échec, nouvel essai` en boucle | le client propriétaire ne reçoit ou n'applique pas les props : erreurs F8, version d'ox_lib, `applyTimeout` |
| Véhicule « nu » (sans mods) | le snapshot initial n'a jamais été reçu : rester près du véhicule après `/persist` ; vérifier les logs `security` (props rejetées) |
| `security … props-invalid … invalid:<clé>` | une version d'ox_lib renvoie une valeur hors bornes : ajuster le validateur de cette clé dans `server/security.lua` |
| `rate-limit` fréquents | élargir `Security.rateLimits` |
| Doublons | vérifier l'ordre « ranger » de qbx_garages (checklist) et les logs `anti-dupe` |
| Un véhicule perd sa persistance sans raison | log `exclusion … entré dans « zone »` : zone ou bucket exclu trop large dans `Config.Exclusions` |
| `resmon` élevé | `/pprofile` : regarder le pire tick du streamer, la file et le flush ; augmenter `tickInterval`, réduire les plafonds |
