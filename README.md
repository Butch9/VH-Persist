# bluff-persist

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
- Grille de chunks (350 m par défaut). Au démarrage, seules les métadonnées légères sont chargées. Les props sont chargées à la demande, avec un cache LRU.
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
| FXServer artifact **≥ 10731** + OneSync (Infinity) | `CreateVehicleServerSetter`, `SetEntityOrphanMode` (imposé par `fxmanifest.lua`, même minimum que qbx_core) | oui |
| `ox_lib` | callbacks, menus, cache, logger | oui |
| `oxmysql` (MariaDB 10.6+) | base de données | oui |
| `qbx_core` | joueurs, table des véhicules | oui |
| `qbx_vehicles` / `qbx_garages` | véhicules possédés, état garage | via adaptateur `garage` |
| `qbx_vehiclekeys` | clés | via adaptateur `keys` (optionnel) |
| `ox_fuel` | carburant (statebag `fuel`) | via adaptateur `fuel` |

Aucune modification des ressources Qbox n'est nécessaire.

---

## 3. Installation

1. Copier le dépôt dans `resources/[bluffrp]/bluff-persist`. Le dossier **doit** s'appeler `bluff-persist`, sinon un avertissement s'affiche au démarrage.
2. Dans `server.cfg`, **après** ox_lib, oxmysql, qbx_core, qbx_vehicles, qbx_garages, qbx_vehiclekeys et ox_fuel :
   ```cfg
   ensure bluff-persist

   # Requis par ox_lib (souvent déjà présent) : permet à ox_lib d'ajouter les ACE.
   # Sans cette ligne, l'ACE staff n'est pas posée et TOUTES les commandes staff sont refusées.
   add_ace resource.ox_lib command.add_ace allow

   # La persistance intégrée de qbx_core doit rester désactivée (sinon doublons).
   setr qbx:enableVehiclePersistence false

   # Optionnel : webhook Discord pour les logs staff/sécurité.
   # Utiliser « set », PAS « setr » : l'URL ne doit pas être envoyée aux clients.
   set bluff_persist_webhook "https://discord.com/api/webhooks/..."
   ```
3. Base de données : les tables sont créées et mises à jour automatiquement au démarrage (`Database.autoInstall = true`), via les migrations versionnées de `sql/migrations/` (suivies dans la table `persist_schema`). Sans ce réglage, importer les fichiers de `sql/migrations/` dans l'ordre.
   Optionnel : `sql/optional_fk.sql` ajoute une clé étrangère `ON DELETE CASCADE` vers `player_vehicles`.
4. Permissions : les commandes staff sont réservées au groupe ACE `Permissions.group` (`group.admin` par défaut). La ressource accorde à ce groupe l'ACE `bluff-persist.staff`, vérifiée par chaque callback staff.
5. Vérifier la [checklist d'intégration](#12-checklist-dintégration), puis dérouler [`TESTS.md`](TESTS.md) avec `Debug = true`.

---

## 4. Configuration

Tout se règle dans deux fichiers entièrement commentés en français :
- **`config/shared.lua`** : envoyé aux clients. Uniquement ce dont le client a besoin (langue, adaptateurs, chunks, déformation, déclencheurs de snapshot, commande joueur).
- **`config/server.lua`** : jamais envoyé aux clients. Seuils de sécurité, exclusions, politiques, SQL, streaming, commandes staff. Un tricheur ne peut pas les lire.

| Section | Contenu |
|---|---|
| `Debug`, `Locale` | logs détaillés ; langue `fr` / `en` / `auto` |
| `Bridge` | adaptateur choisi par catégorie (framework, garage, clés, carburant, kilométrage, logs) |
| `Garage` | table/colonnes de `player_vehicles`, valeurs de `state`, garage fourrière, cache d'état, garde-fou de purge au démarrage |
| `Keys`, `Database` | remise des clés au respawn ; installation auto des tables |
| `Chunks` | taille des chunks, grille fine (cellules de 50 m) pour l'évaluation des joueurs en mouvement |
| `Streaming` | rayons de spawn/despawn, intervalles, budgets, plafonds, timeouts |
| `Save` | auto-persistance, intervalle de flush, déclencheurs client, débit et équité de la file de snapshots |
| `Deformation` | grille d'échantillonnage, compression, réglages de réapplication |
| `AntiDupe` | types de population ignorés (trafic PNJ) ; sort des copies d'un véhicule en jeu (`duplicates`) ; preuve d'origine exigée pour reprendre un véhicule « en données » (`requireGarageProof`) |
| `Exclusions` | buckets, plages de buckets et zones (altitude, boîte, sphère) sans persistance : shells, intérieurs |
| `Policies` | détruit / eau (confirmée par la position serveur : `waterMaxZ`, `waterZones`) / abandon / suppression externe, prix fourrière |
| `Cache` | taille du cache LRU des données lourdes |
| `Security` | distances, taille max des props, rate limits, seuil d'alerte |
| `Permissions`, `Commands`, `Admin`, `LoadTest`, `Logs` | ACE, noms des commandes, panneau, test de charge, webhook |

**Validation au démarrage.** Toute la configuration est vérifiée avant le chargement du reste (`server/configcheck.lua`) : types, bornes, valeurs permises, cohérences (rayon de despawn > rayon de spawn + 20 m, `Chunks.size` ≥ `despawnRadius`, commandes distinctes…) et **clés inconnues** (une faute de frappe comme `spawnRadus` est signalée au lieu d'être ignorée). En cas d'erreur, toutes les erreurs sont listées d'un coup dans la console et la ressource reste **inactive** (`GetStatus().error`). Ajouter un réglage = l'ajouter aussi au schéma de `server/configcheck.lua` (un test le vérifie).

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
| `/pprofile` | staff / console | statistiques (entités, file, attente de la file de snapshots, véhicules à sauver, durée du dernier flush, cache…) |
| `/pcheck` | staff / console | autodiagnostic : vérifie la cohérence de tout l'état en mémoire (index, compteurs, entités, statebags, positions, sauvegarde). « aucune anomalie » attendu |
| `/ploadtest <n>` / `clear` | staff | génère *n* véhicules de test autour de soi / les supprime |

Toutes les actions staff sont journalisées (`lib.logger`, console, webhook Discord optionnel).

---

## 6. Exports

### Serveur
```lua
-- Le véhicule (handle d'entité serveur) est-il persistant ?
local ok, id = exports['bluff-persist']:IsPersistent(vehicle)

-- Rendre persistant / retirer. BLOQUANT (accès base) : appeler depuis un thread.
-- opts (création seulement) : { frozen = bool, invincible = bool }
local ok, idOrErr = exports['bluff-persist']:SetPersistent(vehicle, true, { frozen = false })
local ok, id      = exports['bluff-persist']:SetPersistent(vehicle, false)

-- Véhicules persistants d'un joueur (résumés : id, plate, model, x, y, z, state 'live'|'data', destroyed…)
local list = exports['bluff-persist']:GetPersistentVehicles(citizenid)

-- Sauvegarde immédiate d'un véhicule (snapshot du propriétaire s'il est en jeu). BLOQUANT.
local saved = exports['bluff-persist']:ForceSave(persistentId)

-- Résumé d'un véhicule
local rec = exports['bluff-persist']:GetRecord(persistentId)

-- État de la ressource (monitoring) : { ready, error, vehicles, live, dirty, flushFailures,
-- quarantined, pendingDeletes, snapshotQueue, snapshotWaitMs, startedAt }. ready = false → inactive.
local status = exports['bluff-persist']:GetStatus()

-- Autodiagnostic (même contrôle que /pcheck) : ok, nombre d'anomalies, { anomalies (20 max) }
local ok, total, problems = exports['bluff-persist']:SelfCheck()
```
Codes d'erreur de `SetPersistent` : `invalid_entity`, `already_persistent`, `excluded_zone`, `invalid_plate`, `busy`, `plate_conflict`, `model_mismatch`, `unproven_origin`, `not_ready`, `db_error`, `not_persistent`, `error`.
Avant la fin du démarrage, tous les points d'entrée (events, callbacks, exports, commandes) refusent le travail (`not_ready`).

### Client
```lua
local persistent = exports['bluff-persist']:IsPersistent(vehicle) -- lit la statebag persistentId
```

### Statebags d'entité (lecture seule pour les autres ressources)
`persistentId` (int), `qbxp:ready` (props appliquées), `qbxp:inv` (invincible), `qbxp:frozen` (gelé par le staff).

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
| `config/` | `shared.lua` (envoyé aux clients), `server.lua` (serveur seulement) |
| `sql/migrations/` | schéma versionné, appliqué au démarrage (`persist_schema`) |

**Écrire un adaptateur** : créer `bridge/<catégorie>/<nom>/server.lua` (et `client.lua` pour `fuel`, `mileage` et `notify`) avec la même interface que l'adaptateur existant (documentée en tête de chaque fichier), puis mettre `Config.Bridge.<catégorie> = '<nom>'`.

**Notifications** (`Config.Bridge.notify`) : `bluff_ui` (défaut) envoie toutes les notifications du script (commandes, menus, fourrière, staff) dans le bandeau de `bluff-ui` (export client `notifier`, event serveur `bluff-ui:notifier`), avec repli automatique sur `lib.notify` si `bluff-ui` n'est pas démarrée ; `ox_lib` force `lib.notify`.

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
- **Validation** : netId, `persistentId` (statebag ↔ index serveur), émetteur propriétaire réseau ou conducteur, distance, plaque et modèle (comparés au record **et** à l'entité réelle), jeton d'application, correction de position (nombres finis, 50 m, altitude plausible), réponse à une demande serveur liée au véhicule demandé.
- **Assainissement des props** : liste blanche typée et bornée (mods −1..255, couleurs, santés −4000..1000, carburant, extras, vitres/portes/pneus…). Les clés inconnues ne sont gardées que si ce sont de petits scalaires. Taille JSON maximale de 16 Ko. Les déformations sont validées strictement (grille, index, bornes, taille).
- **Démarrage** : tant que `ready` est faux, aucun point d'entrée ne fait de travail.
- **Rate limiting** par seau à jetons, par joueur et par point d'entrée, appliqué **avant** toute journalisation (un envoi mal formé ou un non-staff qui spamme ne peut pas inonder les logs). Au plus 10 lignes de sécurité par joueur et par 5 minutes, puis une seule alerte (log + webhook).
- **Logs** : texte venant d'un client (nom, clés de props) nettoyé et tronqué ; webhook avec mentions désactivées (`allowed_mentions`), file plafonnée à 200 messages.
- **Politiques** : « détruit » et « dans l'eau » ne sont appliqués que si le serveur le confirme (santé du moteur ; position sous le niveau de la mer ou dans une `waterZone`). Un client ne peut pas faire partir le véhicule d'un autre joueur en fourrière.
- **Anti-dupe** :
  - l'état garage est revérifié avant chaque spawn ;
  - un véhicule rangé ou en fourrière perd sa persistance ;
  - un véhicule persistant **en jeu** n'est **jamais** remplacé : qbx_garages refuse de sortir un véhicule dont la plaque est déjà sur la map, donc toute autre entité avec cette plaque est une copie. Elle est supprimée (`AntiDupe.duplicates`) ; si un client l'a créée, il reçoit un avertissement de sécurité. Seule exception, la course : si le garage sort le véhicule (origine prouvée) pendant que le streamer fait apparaître sa copie persistante (moins de 15 s), le véhicule du garage gagne ;
  - un véhicule persistant **en données** (pas en jeu) n'est repris par une autre entité (sortie de fourrière…) que si son origine est **prouvée** : créée par le serveur ET porteuse de la statebag serveur `vehicleid` posée par qbx_garages pour ce véhicule (`AntiDupe.requireGarageProof`). Sinon rien n'est supprimé ni transféré, le spawn est reporté et l'incident journalisé ;
  - une copie doit être du même modèle, véhicule staff compris ;
  - une plaque clonée sur un autre modèle est refusée.
- **Incohérences** journalisées : plaque modifiée, modèle différent, véhicule téléporté (plus de 250 m en un tick).
- **Statebags** : `set sv_stateBagStrictMode true` empêche les clients d'écrire les statebags d'entité. La ressource ne s'en sert pas pour sa sécurité (chaque statebag est recoupé avec l'index serveur), mais c'est une bonne protection générale. À tester avec vos autres scripts avant de l'activer (voir checklist).
- **Confiance assumée** : le propriétaire réseau rapporte les props (mods, santé) comme pour qbx_garages ; le carburant vient d'ox_fuel (alimenté par le client). Les exports serveur (`SetPersistent`, `ForceSave`…) sont ouverts à toutes les ressources serveur.

---

## 10. Limites connues

- **Déformation approximative.** Il n'existe aucun natif pour lire ou écrire la déformation. On l'échantillonne sur une grille (90 points par défaut), puis on la ré-applique avec `SetVehicleDamage` en plusieurs passes. Le résultat est proche, mais ce n'est pas une copie exacte :
  - on ne peut imposer ni la direction ni la forme ;
  - le rendu dépend du modèle ;
  - `SetVehicleDamage` n'enfonce la carrosserie que si le choc est donné **hors** de la carrosserie (point mesuré × `positionScale` = 2) avec un **grand rayon** (`radius` = 1000), et sur un véhicule **non gelé** (le script le dégèle localement le temps des passes). Mesuré en jeu : × 1 ou rayon 0,6 → 0 m ;
  - `damageMultiplier` reste à ajuster en jeu selon les modèles.

  `SetVehicleDamage` peut aussi casser des éléments. On ré-applique ensuite l'usure enregistrée, mais une vitre cassée par la réapplication ne peut pas être réparée sans tout réparer. Pour éviter une dérive à chaque respawn, la déformation n'est re-mesurée qu'après de **nouveaux** dégâts.
- **Pop-in.** Les véhicules apparaissent à `spawnRadius` (300 m) quand on approche normalement. Après une téléportation, une connexion ou la libération d'un plafond, les véhicules proches apparaissent immédiatement : c'est inévitable, mais les plus proches passent en premier.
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
| Statebags | `persistentId`, `qbxp:ready`, `qbxp:inv`, `qbxp:frozen` | minimales |
| Gel au spawn | Gel jusqu'à l'ack | évite la chute sous la map si la collision n'est pas chargée |
| Delta | JSON canonique (clés triées) + `GetHashKey` | `json.encode` ne garantit pas l'ordre des clés |
| Requêtes | Paramétrées (`?`) via oxmysql ; flush en `MySQL.transaction` | pas d'injection, atomicité des lots |
| Locales | JSON dans `locales/`, chargeur interne | `Config.Locale = 'fr'` impose le français indépendamment de la convar globale `ox:locale` |
| Auto-persistance | Quand le conducteur descend d'un véhicule possédé « sorti » | aucune modification de qbx_garages |
| Suppression externe (`/dv`…) | Réapparition (`Policies.externalDelete = 'respawn'`) | seuls `/unpersist`, le garage ou la fourrière retirent la persistance |
| Détruit / eau | **Conservé tel quel** (`'keep'`) : l'épave ou le véhicule coulé reste en place avec tous ses dégâts, marqué « détruit » jusqu'à réparation. Fourrière / assurance possibles par config, après 30 s et seulement si le serveur confirme (santé moteur, position dans l'eau) | `'keep'` par défaut depuis 3.1.0 (une sortie de fourrière ressort le véhicule dans son état du dernier rangement, donc « réparé ») |
| Abandon | 7 jours, fourrière ; véhicules staff exclus | validé en phase 1 |
| Véhicules staff + fourrière | Suppression de la persistance | pas de ligne `player_vehicles` |
| `last_interaction` | Mis à jour quand le conducteur descend ou coupe le moteur | « interaction » = usage réel |
| Config | `config/shared.lua` (client) + `config/server.lua` (serveur seulement) | les seuils de sécurité et zones ne doivent pas être lisibles par un tricheur |
| Webhook | Convar serveur `set` | jamais écrit dans un fichier de la ressource |
| Permissions | `lib.addCommand restricted` + ACE `bluff-persist.staff` | ACE natif, compatible avec les permissions Qbox |
| Hash de modèle / de props | Normalisés en entier signé 32 bits | les natifs peuvent renvoyer la forme signée ou non signée ; colonnes `INT` signées |
| Échec d'écriture | Position invalide jamais envoyée à SQL ; lot en échec rejoué véhicule par véhicule ; 3 échecs → mis de côté 10 min + alerte ; suppression en échec rejouée ; écritures en cours suivies (`inflight`) : un arrêt ou une erreur pendant un flush ne perd rien | un enregistrement fautif ne bloque plus les autres, aucune perte à l'arrêt |
| File de snapshots | 2 modifiés/s (pas de pic resmon), relevé à 6/s au-delà de 40 en file ; 10 en file max par joueur | débit faible au repos, pas de retard en charge, un joueur ne peut pas monopoliser la file |
| Démarrage | Protégé : une erreur rend la ressource inactive avec un message clair (`GetStatus().ready = false`) ; purge annulée si > 50 % (et > 10) des véhicules joueurs ne sont plus « sortis » | évite une ressource à moitié démarrée et une purge de masse sur une requête garage cassée |
| Ressource | À la racine du dépôt | validé en phase 1 |
| Trafic PNJ | Jamais persistant automatiquement ; plaques non suivies par l'anti-doublon (types de population 1–5) | un véhicule du trafic n'est jamais un véhicule de garage ; évite des centaines de lectures par minute |
| Shells / intérieurs | Exclus de la persistance (buckets + zones) ; le garage du shell est géré par le script de logement comme un garage classique | un shell n'existe que quand quelqu'un est dedans et son sol n'est pas vu comme le sol de la map : y persister des véhicules les ferait tomber ou les déplacerait |
| Chunks / streaming | Grille et suivi des joueurs **propres à la ressource**, sans dépendance à `bluff-chunks` | analysé le 2026-12-07 : `bluff-chunks` fait apparaître chez chaque client des éléments fixes non réseau (MLO, PNJ, props), alors qu'un véhicule persisté est une entité réseau unique qui se déplace ; il n'expose aucun export de position ou de proximité des joueurs ; ses cases (200×200×50 m en 3D) ne correspondent pas aux nôtres (350 m à plat) ; un appel d'export entre ressources coûte plus cher que lire la position directement, et un redémarrage de `bluff-chunks` casserait la persistance. Le seul doublon réel (lecture des positions joueurs, ≈ 64 lectures / 1,5 s) est négligeable |

---

## 12. Checklist d'intégration

À vérifier sur le vrai serveur (les points `À VÉRIFIER` du code sont repris ici) :

**Environnement**
- [ ] Artifact FXServer ≥ 10731 et OneSync actif (sinon la ressource refuse de démarrer : `dependencies` du manifest). À VÉRIFIER : `SetEntityOrphanMode` présent sur cet artifact.
- [ ] `add_ace resource.ox_lib command.add_ace allow` dans `server.cfg` : `/padmin` fonctionne pour un admin.
- [ ] `qbx:enableVehiclePersistence` à `false` (sinon avertissement au démarrage et doublons).
- [ ] `exports['bluff-persist']:GetStatus().ready == true` après le démarrage.
- [ ] Optionnel : `set sv_stateBagStrictMode true`, puis vérifier que ox_fuel (carburant à la pompe), qbx_vehiclekeys et vos autres scripts fonctionnent toujours.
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
- [ ] qbx_vehiclekeys : le propriétaire peut ouvrir et démarrer son véhicule après un respawn. Le spawner pose la statebag serveur `vehicleid` (comme qbx_garages) et qbx_vehiclekeys en déduit la statebag `owner`. Sinon, `Keys.giveToOwnerOnSpawn = true` et vérifier la signature `GiveKeys(source, vehicle, skipNotification)`.
- [ ] ox_fuel : le niveau est conservé (statebag `fuel`).

**Natifs serveur**
- [ ] `NetworkGetEntityOwner` sans propriétaire (−1 ou 0 : les deux sont gérés).
- [ ] `GetVehicleType` serveur sur une entité existante (chaîne `automobile`, `bike`…).
- [ ] Épave : `GetVehicleEngineHealth` ≈ −4000 ou `GetEntityHealth` = 0 côté serveur après une explosion.
- [ ] `CreateVehicleServerSetter` avec un modèle inexistant : le client filtre déjà avec `IsModelInCdimage`.
- [ ] `NetworkGetFirstEntityOwner` : renvoie −1 (ou 0) pour un véhicule créé par le serveur (garage, `/pspawn`) et l'id du joueur pour un véhicule créé côté client. Sert à désigner le tricheur ; la protection elle-même n'en dépend pas (un véhicule en jeu n'est jamais remplacé, une reprise exige la preuve du garage).
- [ ] qbx_garages pose bien la statebag serveur `vehicleid` sur le véhicule sorti (`server/spawn-vehicle.lua`) et refuse une sortie de fourrière si la plaque est déjà sur la map (`FindPlateOnServer`).
- [ ] `/pcheck` → « aucune anomalie » après 1 h de jeu chargé.
- [ ] Eau : position z d'un véhicule coulé au port (doit être ≤ `Policies.waterMaxZ`) ; déclarer les lacs dans `Policies.waterZones`.
- [ ] `GetEntityPopulationType` côté serveur : le trafic PNJ doit renvoyer 1 à 5, les véhicules de scripts (garages) 7.
  Vérifier avec `/pprofile` → « véhicules PNJ ignorés (anti-dupe) » qui augmente avec le trafic.
  En cas de doute : `AntiDupe.ignorePopulationTypes = {}` (tout suivre, comportement d'origine).

**Arrêts**
- [ ] `stop bluff-persist` : les requêtes envoyées à oxmysql pendant l'arrêt sont exécutées (sinon, s'appuyer sur les flushs txAdmin et `flushInterval`).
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
| Statique | `tools/static_check.lua` | chaque clé de config lue existe (le client ne lit que `config/shared.lua`), chaque event réseau a sa garde `ready` et son rate limit avant tout travail, motifs interdits (code dynamique, shell, diffusion à tous les clients…) |
| Configuration | `tools/config_test.lua` | config livrée valide, 26 erreurs typiques détectées (type, borne, valeur permise, clé inconnue, incohérence), schéma complet, ressource inerte si la config est invalide (33 tests) |
| Unitaires | `tools/test_pure.lua` | chunks, hash, JSON canonique, empreinte rapide, index spatial, compteurs par chunk, LRU (29 tests) |
| Serveur simulé | `tools/sim_test.lua` → `tools/sim_tests/00_demarrage.lua` … `08_audit_v2.lua` (un fichier par thème, exécutés dans l'ordre sur le même monde simulé) | streaming, file, plafonds, hystérésis, anti-dupe, write-behind, snapshot de despawn, lissage des snapshots, sécurité, politiques, exclusions, exports, audit de sécurité (eau falsifiée ou entité disparue, copies de plaque en jeu / en données / staff, demandes croisées, corrections NaN, spam de logs, webhook), points d'entrée avant démarrage, arrêt et erreur pendant un flush, ré-adoption, équité de la file, **fuzz réseau** (3 000 envois hostiles ou presque valides), plafond global atteint puis libéré, course sortie de garage / spawn, autodiagnostic après chaque groupe. Déterministe : le découpage du streamer suit le temps virtuel (170 scénarios) |
| Client simulé | `tools/client_test.lua` | application des props, position (sous la map / eau / pont), déformation (format compatible avec le validateur serveur, réapplication), snapshots (sortie, moteur, dégâts, demande), menus, overlay, aucun thread au repos, config client sans réglage serveur (61 tests) |
| Resmon simulé | `tools/resmon_sim.lua` | coût CPU par image dans 14 scénarios serveur/client, comparé aux cibles. Mesure reproductible (meilleur temps de 3 exécutions réparti par comptage d'instructions, voir docs/RESMON.md). Lancé par `RESMON=1 ./tools/check.sh` (≈ 10 min) |
| Fuzz | `tools/fuzz_test.lua [graine]` | JSON canonique (aller-retour, ordre des clés), assainissement des props et de la déformation, corrections de position (NaN, infinis), texte des logs, sur des milliers d'entrées aléatoires et hostiles (5 graines) |
| SQL réel | `tools/db_test.lua` | requêtes réelles contre MariaDB : installation idempotente, index, lots, rollback, adaptateur garage sur le schéma `player_vehicles` de qbx_vehicles, clé étrangère optionnelle, injection, position invalide jamais écrite, isolation d'une vraie erreur SQL dans un lot, mise de côté, suppressions rejouées (71 tests). Ignoré si aucun MariaDB local ; utilise une base dont le nom contient `test` |

**Vérification automatique** : `.github/workflows/check.yml` lance `./tools/check.sh` à chaque push sur `main` et chaque pull request, sur MariaDB 10.6 et 10.11 (jeton en lecture seule, action épinglée par SHA, luacheck en version fixe). Un push qui casse un test apparaît en rouge sur GitHub. Pour qu'un rouge **bloque** un push, activer une règle de protection de branche sur `main` (Settings → Branches) exigeant ce check.

**Versions** : `version` dans `fxmanifest.lua` (SemVer) et [`CHANGELOG.md`](CHANGELOG.md) pour chaque version.

**Bonnes pratiques FiveM / Lua appliquées**
- Lua 5.4 et `use_experimental_fxv2_oal`. Modules chargés par `require` (convention Qbox), aucune variable globale (vérifié par luacheck).
- Un module par responsabilité. Ressources externes isolées dans `bridge/`, aucune modification de Qbox.
- Côté client, aucune tâche permanente. Les boucles de fond sont protégées (`U.every`) : une erreur est journalisée sans arrêter la tâche.
- Gros envois réseau en événement latent (`TriggerLatentClientEvent`). Les props ne sont envoyées qu'au propriétaire réseau, jamais diffusées par statebag.
- Serveur autoritaire : seuls 3 events réseau, validés et limités en débit. Permissions ACE, requêtes SQL paramétrées.
- Tables indexées par joueur ou par entité nettoyées à la déconnexion ou à la suppression (pas de fuite mémoire).
- Pas de parcours de tous les véhicules dans les chemins fréquents : index par chunk, par propriétaire et par plaque.
- Schéma SQL versionné (`sql/migrations/`), config entièrement commentée et séparée client / serveur, aucun secret ni seuil de sécurité dans les fichiers envoyés aux clients.

- `tools/sim/runtime.lua` simule le runtime FiveM (threads, temps virtuel, entités, propriétaire réseau = joueur le plus proche, statebags, oxmysql, ox_lib). Ce n'est **pas** une émulation de GTA/OneSync : il vérifie la logique. Le rendu, la physique et les vrais natifs restent couverts par [`TESTS.md`](TESTS.md).

---

## 14. Dépannage

| Symptôme | Piste |
|---|---|
| `config : …` puis « configuration invalide … INACTIF » | corriger chaque ligne signalée dans `config/shared.lua` ou `config/server.lua` (toutes sont listées), puis `restart bluff-persist` |
| Rien ne réapparaît | `Debug = true` ; vérifier `N véhicule(s) persistant(s) chargé(s)` au démarrage ; `/pdebug` pour voir les états |
| `apply … échec, nouvel essai` en boucle | le client propriétaire ne reçoit ou n'applique pas les props : erreurs F8, version d'ox_lib, `applyTimeout` |
| Véhicule « nu » (sans mods) | le snapshot initial n'a jamais été reçu : rester près du véhicule après `/persist` ; vérifier les logs `security` (props rejetées) |
| `security … props-invalid … invalid:<clé>` | une version d'ox_lib renvoie une valeur hors bornes : ajuster le validateur de cette clé dans `server/security.lua` |
| `rate-limit` fréquents | élargir `Security.rateLimits` |
| Doublons | vérifier l'ordre « ranger » de qbx_garages (checklist) et les logs `anti-dupe` |
| Un véhicule perd sa persistance sans raison | log `exclusion … entré dans « zone »` : zone ou bucket exclu trop large dans `Config.Exclusions` |
| `resmon` élevé | `/pprofile` : regarder le pire tick du streamer, la file et le flush ; augmenter `tickInterval`, réduire les plafonds |
| `/pcheck` signale des anomalies | noter les lignes et `/pprofile`, redémarrer la ressource (l'état est reconstruit depuis la base) ; signaler le cas : c'est un bug |
| `anti-dupe … copie non prouvée … spawn reporté` | une autre ressource a créé un véhicule avec la plaque d'un véhicule persistant : vérifier qu'il vient bien de qbx_garages (statebag `vehicleid`) ou mettre `AntiDupe.requireGarageProof = false` |
| `démarrage interrompu` / ressource inactive | message juste au-dessus dans la console (base, `Config.Garage`…) ; `GetStatus().error` ; corriger puis `restart bluff-persist` |
| `boot:alert … purge annulée` | la table des garages dit que la plupart des véhicules ne sont plus « sortis » : vérifier `Config.Garage` (table, colonnes, valeurs de `state`). Rien n'a été supprimé |
| `save:failed … mis de côté` | un véhicule n'arrive pas à s'écrire en base (valeur invalide, contrainte) : erreur oxmysql dans la console ; il est retenté toutes les 10 min sans bloquer les autres |
| Commandes staff refusées à un admin | `add_ace resource.ox_lib command.add_ace allow` manquant dans `server.cfg` |
| Véhicule dans l'eau jamais envoyé en fourrière | position non confirmée : régler `Policies.waterMaxZ` ou déclarer le plan d'eau dans `Policies.waterZones` |
