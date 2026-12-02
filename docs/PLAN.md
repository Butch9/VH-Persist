# qbx_persistence — Plan d'architecture (Phase 1)

> Statut : **validé** (réponses par défaut aux questions de la section 12). Implémenté en phases 2 à 8 ; écarts et détails dans le README.
> Légende : `À VÉRIFIER` = point que je ne peux pas confirmer sans serveur réel.

---

## 1. Vue d'ensemble

```
                 ┌──────────────────────── SERVEUR (autoritaire) ─────────────────────────┐
 BDD (froid)     │  Store (RAM = source de vérité)                                         │
 ┌───────────┐   │   ├─ Records[id]        métadonnées légères (toujours en RAM)           │
 │persist_*  │◄──┤   ├─ ChunkIndex[bucket][chunkKey] = {ids…, version}                     │
 │ tables    │   │   ├─ HeavyCache (LRU)   props JSON + déformation (à la demande)          │
 └───────────┘   │   └─ Live[id] = entity/netId (anti-doublon)                             │
   ▲  flush par  │                                                                         │
   │  lots       │  Streamer (thread 1,5 s)  ──► SpawnQueue (tas min, budget/tick) ──► Spawner│
   │  (write-    │        │ despawn (hystérésis)                       │ CreateVehicleServerSetter
   │  behind)    │        ▼                                            ▼                    │
   └─────────────┤  Saver (dirty flags, hash delta)  ◄── snapshots ── client propriétaire  │
                 │  Bridge/ (framework, garage, clés, carburant, km, logs)                  │
                 └─────────────────────────────────────────────────────────────────────────┘
                 ┌──────────────── CLIENT (léger, aucune boucle Wait(0) permanente) ──────┐
                 │ applique props+déformation quand le serveur le lui demande (propriétaire)│
                 │ envoie un snapshot sur : sortie conducteur, moteur coupé, dégâts, demande│
                 └─────────────────────────────────────────────────────────────────────────┘
```

Principes :
1. **Un véhicule persisté n'est une entité que près d'un joueur.** Sinon il n'existe qu'en RAM serveur (métadonnées) + BDD.
2. **Deux niveaux de données** : métadonnées en RAM dès le boot ; props/déformation chargées à la demande (LRU).
3. **RAM = vérité en runtime**, BDD = stockage froid alimenté en write-behind.
4. **Le serveur décide de tout** : spawn, despawn, suppression. Le client ne fait qu'appliquer et rapporter, et tout ce qu'il rapporte est validé.

---

## 2. Base de données

### 2.1 Choix : table dédiée **liée** à `player_vehicles` (pas de duplication de la propriété)

| Option | Avantages | Inconvénients |
|---|---|---|
| A. Ajouter des colonnes à `player_vehicles` | une seule table | modifie le schéma Qbox (interdit), conflits avec qbx_garages qui réécrit `mods` à chaque rangement, pas de support des véhicules staff (sans propriétaire) |
| **B. Tables dédiées + `vehicle_id` → `player_vehicles.id`** ✅ | zéro modification Qbox ; écritures fréquentes sans toucher aux tables Qbox ; véhicules staff supportés (`vehicle_id NULL`) ; boot ultra léger | les props « monde » sont un snapshot distinct de `player_vehicles.mods` (voulu : elles contiennent l'état d'usure, que le garage ne stocke pas) |

- **Propriété, état garage (`state`), fourrière** → restent dans `player_vehicles` (source Qbox). On ne fait que les **lire** et, pour la fourrière/abandon, les **mettre à jour** via l'adaptateur garage.
- **État monde** (position, bucket, props complètes, déformation) → nos tables.
- Pas de clé étrangère SQL forcée par défaut (le script échouerait si `player_vehicles` diffère) ; un script optionnel `sql/optional_fk.sql` ajoute `ON DELETE CASCADE`. Sinon, réconciliation au boot + hooks.

### 2.2 Schéma (MariaDB 10.6+, InnoDB, utf8mb4)

```sql
-- Métadonnées légères : seule table lue intégralement au boot
CREATE TABLE IF NOT EXISTS `persist_vehicles` (
  `id`               INT UNSIGNED      NOT NULL AUTO_INCREMENT, -- = persistent_id
  `vehicle_id`       INT               NULL DEFAULT NULL,       -- player_vehicles.id (NULL = véhicule staff)
  `citizenid`        VARCHAR(50)       NULL DEFAULT NULL,
  `plate`            VARCHAR(8)        NOT NULL,                -- trim + majuscules
  `model`            VARCHAR(64)       NOT NULL,
  `model_hash`       INT               NOT NULL,                -- joaat signé 32 bits (tel que vu en Lua)
  `vtype`            VARCHAR(16)       NOT NULL DEFAULT 'automobile', -- requis par CreateVehicleServerSetter
  `x` FLOAT NOT NULL, `y` FLOAT NOT NULL, `z` FLOAT NOT NULL, `heading` FLOAT NOT NULL,
  `chunk_x`          SMALLINT          NOT NULL,
  `chunk_y`          SMALLINT          NOT NULL,
  `bucket`           INT UNSIGNED      NOT NULL DEFAULT 0,
  `flags`            SMALLINT UNSIGNED NOT NULL DEFAULT 0,      -- bits, cf. 2.3
  `props_hash`       INT               NOT NULL DEFAULT 0,      -- hash du JSON canonique (delta)
  `last_interaction` INT UNSIGNED      NOT NULL,                -- epoch (s) : politique d'abandon
  `created_at`       TIMESTAMP         NOT NULL DEFAULT CURRENT_TIMESTAMP,
  `updated_at`       TIMESTAMP         NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  PRIMARY KEY (`id`),
  UNIQUE KEY `uq_plate`      (`plate`),
  UNIQUE KEY `uq_vehicle_id` (`vehicle_id`),
  KEY `idx_chunk`            (`chunk_x`, `chunk_y`),
  KEY `idx_citizenid`        (`citizenid`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Données lourdes : lues seulement au spawn (puis cache LRU)
CREATE TABLE IF NOT EXISTS `persist_vehicle_props` (
  `id`    INT UNSIGNED NOT NULL,
  `props` MEDIUMTEXT   NOT NULL,  -- JSON canonique : lib.getVehicleProperties assaini + extras (carburant, km, moteur)
  PRIMARY KEY (`id`),
  CONSTRAINT `fk_pvp_id` FOREIGN KEY (`id`) REFERENCES `persist_vehicles`(`id`) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Déformation : ligne présente UNIQUEMENT si le véhicule est déformé
CREATE TABLE IF NOT EXISTS `persist_vehicle_deformation` (
  `id`      INT UNSIGNED     NOT NULL,
  `version` TINYINT UNSIGNED NOT NULL,  -- version/nb de points de l'échantillonnage
  `data`    TEXT             NOT NULL,  -- points déformés seulement, arrondis
  PRIMARY KEY (`id`),
  CONSTRAINT `fk_pvd_id` FOREIGN KEY (`id`) REFERENCES `persist_vehicles`(`id`) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
```

Notes :
- `persistent_id` = PK `id` (indexée de fait). `plate` unique, `citizenid` et `(chunk_x, chunk_y)` indexés comme demandé.
- `chunk_x/chunk_y` sont recalculés au boot si la taille de chunk change dans la config (mise à jour au flush suivant).
- Requêtes **paramétrées uniquement** (`?`), via `MySQL.prepare` (vraies requêtes préparées) et `MySQL.transaction` pour les flushs atomiques.

### 2.3 Flags (bits)
`1` verrouillé · `2` gelé · `4` invincible · `8` moteur allumé · `16` véhicule staff · `32` détruit (épave) · `64` véhicule de test (charge) · `128` déformé.

---

## 3. Modèle mémoire (serveur)

```lua
Record = {
  id, vehicleId, citizenid, plate, model, hash, vtype,
  x, y, z, h, cx, cy, bucket, flags, propsHash, lastInteraction,
  -- runtime uniquement
  entity, netId, spawnState, -- 'data' | 'queued' | 'spawning' | 'applying' | 'live'
  dirty,                     -- bits : META / PROPS / DEFORM / DELETE
}
```
- **ChunkIndex** : `[bucket][key] = { ids = {[id]=true}, count, version }`, avec `key = (cx + 32768) * 65536 + (cy + 32768)` (entier = hash spatial `chunkX:chunkY` sans allocation de chaîne).
- **HeavyCache** : LRU (taille configurable, ex. 512) ; les entrées **sales ou en cours de spawn sont épinglées** (jamais évincées avant flush).
- **Live** : `persistentId → entity`, plus `plateIndex` pour l'anti-doublon.
- Ordre de grandeur : ~300 o/record → 20 000 véhicules ≈ 6 Mo.

---

## 4. Flux de données

### 4.1 Boot
1. `SELECT` des colonnes légères de `persist_vehicles` (1 requête).
2. Réconciliation via l'adaptateur garage (1 requête jointe sur `player_vehicles`) : véhicules supprimés, rangés ou en fourrière entre-temps → retirés de la persistance.
3. **Adoption** : scan de `GetAllVehicles()` ; une entité ayant la statebag `persistentId` connue (restart de la ressource seule) est ré-adoptée au lieu d'être respawnée.
4. Démarrage du streamer et du timer de flush.

### 4.2 Streaming (thread serveur, intervalle 1–2 s)
1. Lecture position + bucket de chaque joueur (`GetPlayerPed`, `GetEntityCoords`, `GetPlayerRoutingBucket`).
2. **Ré-évaluation du spawn seulement si utile** : le joueur a bougé de plus de `X` m, changé de chunk/bucket, ou la `version` d'un chunk voisin a changé. Un joueur immobile coûte ~0.
3. Pour chaque joueur à ré-évaluer : chunks voisins (anneau = `ceil(despawnRadius / chunkSize)`), véhicules `data` à moins de `spawnRadius` → **SpawnQueue** (tas min trié par distance au joueur le plus proche).
4. **Despawn** : on parcourt seulement les véhicules **live** (≤ plafond global) ; on lit leur position réelle (mise à jour du record et ré-indexation de chunk si déplacé), et si aucun joueur du même bucket n'est à moins de `despawnRadius` (> `spawnRadius` : **hystérésis**) → snapshot puis suppression de l'entité.
5. **SpawnQueue** consommée dans une boucle séparée : max `N` spawns par tick, **plafond global** et **plafond par zone** (les K plus proches d'un joueur, pour un parking de 400 véhicules).

### 4.3 Spawn (exclusivement serveur)
1. Anti-doublon : `Live[id]` existe et `DoesEntityExist` ? → stop. Une entité **non persistée** avec la même plaque existe (sortie du garage entre-temps) ? → elle **gagne** : on lui transfère le `persistentId` et on abandonne l'ancien snapshot. État garage ≠ `out` ? → on retire la persistance.
2. Chargement des props (LRU ou `SELECT` unitaire).
3. `CreateVehicleServerSetter(hash, vtype, x, y, z, h)` → attente `DoesEntityExist` (timeout) → `SetEntityOrphanMode(veh, 2)` (KeepEntity) → `SetEntityRoutingBucket` → `SetVehicleNumberPlateText` → `SetVehicleDoorsLocked` / `FreezeEntityPosition` selon flags.
4. Statebags **minimales** : `persistentId` (int) et `qbxp:applied` (bool). Rien de lourd.
5. Attente d'un propriétaire réseau (`NetworkGetEntityOwner`), puis **événement ciblé** `qbx_persistence:client:apply` envoyé **au seul propriétaire** avec props + déformation + jeton. → Aucune grosse donnée répliquée à tous les clients ni gardée dans une statebag.
6. Le client applique (`lib.setVehicleProperties`, déformation, carburant via adaptateur), **valide la position** (sol / eau / sous la map → repositionnement sûr), puis acquitte avec le jeton. Sans ack (timeout ou migration de propriétaire) → renvoi au nouveau propriétaire (max 3 essais).
7. Bridge : `keys.onSpawn`, `fuel.onSpawn`.

> Pourquoi pas la statebag `setVehicleProperties` de Qbox ? Elle réplique les props à tous les clients qui ont l'entité. L'envoi ciblé au propriétaire fait la même chose (c'est le propriétaire qui applique) sans diffusion. Une option de config permet de basculer sur la statebag Qbox si tu préfères.

### 4.4 Sauvegarde (write-behind)
- **Déclencheurs client** (seulement pour un véhicule portant `persistentId`) : sortie du conducteur (`lib.onCache('vehicle')`, sans boucle), moteur coupé (vérif 1 s **uniquement quand on conduit** un véhicule persistant), dégâts (`gameEventTriggered` → `CEventNetworkEntityDamage`, avec anti-rebond).
- **Déclencheurs serveur** : véhicule déplacé sans conducteur puis immobile (poussé, remorqué : détecté dans la passe de despawn via `GetEntityCoords`/`GetEntityVelocity`) → demande de snapshot au propriétaire ; despawn par éloignement → snapshot.
- Fallback serveur si aucun client ne répond : position, heading, bucket, santés (`GetVehicleEngineHealth`, `GetVehicleBodyHealth`, `GetVehiclePetrolTankHealth`), verrou, carburant (statebag).
- **Delta** : le serveur assainit, sérialise en **JSON canonique** (clés triées) et compare `GetHashKey(json)` au `propsHash` ; identique → rien n'est marqué sale. Position modifiée → seulement `dirty META` (UPDATE léger).
- **Flush** toutes les `X` s : une `MySQL.transaction` regroupant les UPDATE/UPSERT/DELETE des records sales. Flush complet sur `onResourceStop`, `txAdmin:events:scheduledRestart` (à T-60 s puis T-10 s), `txAdmin:events:serverShuttingDown`.

### 4.5 Sortie / retour garage, fourrière
- **Sortie du garage** : aucune modification de qbx_garages. À la sortie du conducteur d'un véhicule possédé (état `out`) et non persistant → persistance automatique (configurable).
- **Rangement / fourrière par une autre ressource** : l'entité disparaît → `entityRemoved` → on lit l'état via l'adaptateur garage : `garaged`/`impounded` → suppression de la persistance (+ notification) ; sinon (suppression externe type `/dv`, script de nettoyage) → politique configurable (`respawn` par défaut ou `drop`).
- Un véhicule ne peut donc pas être à la fois en garage et dans le monde : l'état Qbox fait foi.

---

## 5. Events, callbacks, exports

Préfixe : `qbx_persistence:`. Tous les points d'entrée client → serveur passent par un **wrapper** : rate limit (seau à jetons par joueur et par event) + validation + log en cas de rejet.

| Sens | Nom | Type | Rôle / validation |
|---|---|---|---|
| S→C | `client:apply` | net event ciblé | props + déformation + jeton, envoyé au propriétaire réseau seulement |
| C→S | `server:applied` | net event | ack (jeton, position corrigée éventuelle) ; vérifie propriétaire + jeton + distance |
| C→S | `server:snapshot` | net event | snapshot (raison, props, déformation) ; vérifie propriétaire **ou** conducteur, `persistentId` ↔ netId, plaque, modèle, distance, taille JSON |
| S→C | `client:requestSnapshot` | `lib.callback` (serveur → client) | demande au propriétaire (timeout) |
| C→S | `server:getMyVehicles` | `lib.callback` | menu « Mes véhicules » : liste + coordonnées pour GPS (ses véhicules uniquement) |
| C→S | `server:admin:*` | `lib.callback` | panneau staff (liste chunk, TP, suppression, fourrière, gel) ; ACE vérifié côté serveur à chaque appel |
| S→C | `client:notify` | net event | notifications (fourrière, détruit…) |
| S→C | `client:debug` | net event | données de l'overlay (staff seulement, à la demande) |
| interne | `entityRemoved`, `playerDropped`, `onResourceStop`, `txAdmin:events:*` | events serveur | hooks de cycle de vie |

**Aucun event client ne permet de spawner, déplacer ou supprimer un véhicule persisté.** Le client ne peut qu'envoyer l'état d'un véhicule qu'il possède/conduit, et le serveur le confronte à ce qu'il sait.

Exports serveur : `IsPersistent(veh)`, `SetPersistent(veh, bool, opts?)`, `GetPersistentVehicles(citizenid)`, `ForceSave(id)` (+ `GetRecord(id)` en bonus). Export client : `IsPersistent(veh)` (lit la statebag).

Commandes (staff, ACE `group.admin` par défaut, toutes loguées) : `/persist`, `/unpersist`, `/pspawn` (dialogue : modèle, persistant, verrouillé, gelé, invincible), `/padmin` (panneau), `/pdebug` (overlay), `/pprofile` (profiling), `/ploadtest <n>` et `/ploadtest clear` (tests de charge). Joueur : `/mesvehicules` (ou keybind).

---

## 6. Arborescence

```
fxmanifest.lua          lua54, deps ox_lib / oxmysql / qbx_core
config/shared.lua       config envoyée aux clients (FR)
config/server.lua       config serveur seulement : sécurité, SQL, politiques (FR)
shared/utils.lua        maths chunks, JSON canonique, logs debug
server/
  main.lua              boot, cycle de vie, hooks txAdmin
  store.lua             Records, ChunkIndex, LRU, Live
  db.lua                requêtes paramétrées, flush transactionnel
  streamer.lua          proximité, hystérésis, SpawnQueue (tas min)
  spawner.lua           spawn serveur, apply ciblé, adoption, anti-doublon
  saver.lua             snapshots, dirty flags, delta
  security.lua          rate limit, validation, assainissement des props
  policies.lua          abandon, détruit, eau, suppression externe
  commands.lua          commandes staff + logs
  admin.lua / player.lua callbacks panneau staff / menu joueur
  exports.lua, profiler.lua, loadtest.lua
client/
  main.lua              apply, snapshots, hooks (sortie, moteur, dégâts)
  deformation.lua       échantillonnage + réapplication
  menus.lua             menus ox_lib joueur/staff
  debug.lua             overlay (boucle Wait(0) seulement quand activé)
bridge/
  init.lua              chargement de l'adaptateur choisi en config
  framework/qbx/        citizenid, joueur, permissions
  garage/qbx_garages/   état out/garaged/impounded, fourrière   (+ none/)
  keys/qbx_vehiclekeys/                                         (+ none/)
  fuel/ox_fuel/         statebag `fuel`                         (+ native/)
  mileage/none/         adaptateur vide
  logs/ox_lib/          lib.logger + webhook Discord optionnel
locales/fr.json, en.json
sql/install.sql, sql/optional_fk.sql
README.md, TESTS.md, .luacheckrc
```
Les adaptateurs sont chargés via `require` (ox_lib) selon `Config.Bridge.*` ; ajouter un adaptateur = ajouter un dossier, sans toucher au cœur.

---

## 7. Déformation (phase 5)
- Points d'échantillonnage générés **de façon déterministe** à partir de `GetModelDimensions` et du nombre de points configuré → on ne stocke que `index, dx, dy, dz` des points déformés (arrondis à 2 décimales, seuil configurable).
- Lecture : `GetVehicleDeformationAtPos` (client). Réapplication : `SetVehicleDamage` itératif sur plusieurs frames jusqu'à approcher la valeur cible, puis restauration des santés moteur/carrosserie (que `SetVehicleDamage` modifie).
- Limites (documentées) : approximation, pas une copie exacte ; dépend du modèle ; coût client ponctuel au spawn (étalé sur plusieurs frames).

## 8. Sécurité (phase 6)
- Assainissement des props : liste blanche des clés ox_lib, types attendus, bornes (mods −1..255, couleurs, santés −4000..1000, carburant 0..100), **taille JSON max** (16 Ko par défaut). Rejet + log sinon.
- Détection d'incohérences : plaque ou modèle différent du record, déplacement impossible (téléportation) → log, pas d'écrasement.
- Logs staff : `lib.logger` + webhook Discord optionnel lu depuis une **convar serveur** (`set qbx_persistence_webhook ...`), pour que l'URL ne soit jamais envoyée aux clients (la config partagée est envoyée aux clients).

## 9. Performances visées
- Serveur < 0,5 ms : streamer incrémental (joueurs immobiles ignorés), despawn limité aux entités live, pas de `json.encode` en boucle, flush groupé.
- Client ≈ 0,00–0,02 ms au repos : uniquement des handlers d'événements ; boucle 1 s seulement en conduisant un véhicule persistant.
- `/pprofile` : records, live, file de spawn, dirty, taille LRU, durée du dernier flush et du dernier tick streamer.

## 10. Natifs serveur utilisés (à confirmer sur ton artifact)
`CreateVehicleServerSetter`, `SetEntityOrphanMode` (artifact récent requis — **À VÉRIFIER**), `SetEntityRoutingBucket`, `GetEntityRoutingBucket`, `GetPlayerRoutingBucket`, `NetworkGetEntityOwner` (valeur quand aucun propriétaire : −1 ou 0 — **À VÉRIFIER**, les deux seront gérés), `NetworkGetNetworkIdFromEntity`, `GetVehicleNumberPlateText`, `SetVehicleNumberPlateText`, `SetVehicleDoorsLocked`, `GetVehicleDoorLockStatus`, `FreezeEntityPosition`, `GetVehicleEngineHealth`, `GetVehicleBodyHealth`, `GetVehiclePetrolTankHealth`, `GetEntityVelocity`, `GetVehicleType` (**À VÉRIFIER** sur entité fraîchement créée), `IsVehicleEngineOn` (**À VÉRIFIER** côté serveur, fallback : valeur rapportée par le client), `GetAllVehicles`, `DeleteEntity`, events `entityRemoved`.

## 11. Plan des phases
2. Noyau (save/restore + restart) · 3. Chunks/streaming · 4. Sauvegarde optimisée · 5. Déformation · 6. Sécurité · 7. UX · 8. Optimisation + README. Un commit par phase, checklist ajoutée à `TESTS.md` à chaque phase. Vérification statique à chaque phase : `luac5.4 -p` + `luacheck` (installés dans l'environnement).

---

## 12. Questions bloquantes (défaut proposé entre crochets)

1. **Tables dédiées liées à `player_vehicles`** (option B ci-dessus) ? [oui]
2. **Persistance auto** de tout véhicule perso sorti du garage, dès que le conducteur en sort ? [oui ; sinon opt-in via une commande joueur]
3. **Suppression externe** d'un véhicule persistant (`/dv`, script de nettoyage) : le faire réapparaître ou abandonner la persistance ? [réapparaître ; seul `/unpersist` ou le garage retirent la persistance]
4. **Véhicule détruit / dans l'eau** : [fourrière] — alternatives : assurance (retour garage avec frais), épave conservée, suppression.
5. **Abandon** : délai avant fourrière automatique ? [7 jours] ; frais de fourrière ? [500 $]
6. **Ressource à la racine du dépôt** (le dossier devra s'appeler `qbx_persistence` sur le serveur) ? [oui]
