# bluff-persist — Checklists de tests en jeu

Toutes les checklists, phase par phase, pour la future session de test.
Avant de commencer : `Debug = true` dans `config/shared.lua`, console serveur et F8 ouvertes.
Notation : **▶** action/commande · **✔** résultat attendu.

---

## Phase 2 — Noyau (sauvegarde/restauration + restart)

### 2.1 Démarrage
- ▶ `ensure bluff-persist` (après ox_lib, oxmysql, qbx_core, qbx_vehicles, qbx_garages)
- ✔ Console : `N véhicule(s) persistant(s) chargé(s) en X ms`, aucune erreur rouge.
- ✔ En base : tables `persist_vehicles`, `persist_vehicle_props`, `persist_vehicle_deformation` créées.

### 2.2 Persistance automatique d'un véhicule perso
- ▶ Sortir un véhicule de son garage (qbx_garages), rouler, s'arrêter, descendre.
- ✔ Console (debug) : `auto-persistance <PLAQUE> : true <id>`.
- ✔ `SELECT * FROM persist_vehicles` → une ligne avec `vehicle_id`, `citizenid`, la position.
- ✔ `persist_vehicle_props` → une ligne avec le JSON des props (après ~1 s).
- ▶ Remonter, changer de place, couper le moteur, descendre.
- ✔ Position mise à jour en base (`x`, `y`, `heading`).

### 2.3 Persistance staff
- ▶ Spawner un véhicule quelconque (menu admin Qbox), monter dedans, `/persist`.
- ✔ Notification « Véhicule rendu persistant (id N) », ligne avec `flags` contenant 16 (staff).
- ▶ `/persist` à nouveau → ✔ « déjà persistant ».
- ▶ Joueur non admin : `/persist` → ✔ commande refusée.
- ▶ `/unpersist` dans le véhicule → ✔ notification, ligne supprimée en base (et dans les 2 autres tables).

### 2.4 Restart de la ressource seule
- ▶ Garer 2 véhicules persistants (1 perso, 1 staff) près de soi. `restart bluff-persist`.
- ✔ Console : `2 véhicule(s) ré-adopté(s)` ; les véhicules ne clignotent pas, pas de doublon.

### 2.5 Restart complet du serveur
- ▶ Modifier un véhicule (couleur, jantes, néons, vitres teintées, extras), le garer, descendre. Redémarrer le serveur.
- ✔ Se reconnecter et aller sur place : le véhicule réapparaît au même endroit, même cap, toutes les modifs.
- ✔ Carburant identique (ox_fuel), verrouillage identique.
- ✔ Pas de chute sous la map (le véhicule est gelé jusqu'au chargement du sol).

### 2.6 Garage / fourrière (anti-dupe)
- ▶ Ranger un véhicule persistant dans un garage qbx_garages.
- ✔ Après ~3 s, console (debug) : `persistance retirée : <id> (garage:garaged)` ; ligne supprimée.
- ▶ Faire `/dv` (ou script de nettoyage) sur un véhicule persistant « sorti ».
- ✔ Il réapparaît à sa place après quelques secondes.

### 2.7 Spawn / despawn simple
- ▶ S'éloigner à plus de `despawnRadius` (350 m par défaut) d'un véhicule persistant.
- ✔ L'entité disparaît (vérifier avec un autre joueur ou un outil d'entités), la position est sauvegardée.
- ▶ Revenir à moins de `spawnRadius` (300 m) → ✔ il réapparaît avec ses props.

---

## Phase 3 — Streaming par chunks

Hors jeu : `./tools/check.sh` lance une simulation serveur (400 véhicules, plafonds,
hystérésis, anti-dupe) — 24 tests doivent passer.

### 3.1 Test de charge : 400 véhicules dans un chunk
- ▶ En admin, sur un grand parking plat : `/ploadtest 400`
- ✔ Notification « 400 véhicules de test générés (X ms) ».
- ✔ Les véhicules apparaissent **progressivement** (≈ 40/s), les plus proches d'abord, sans freeze client.
- ✔ Au plus `maxPerPlayer` (80) véhicules en jeu autour de vous.
- ▶ Ouvrir `resmon` → ✔ `bluff-persist` < 0,5 ms serveur, ≈ 0,00–0,02 ms client une fois le spawn fini.
- ▶ Ouvrir la console serveur avec `Debug = true` → ✔ pas de message d'échec `apply … échec`.

### 3.2 Hystérésis et despawn
- ▶ S'éloigner lentement : à ~320 m (entre `spawnRadius` 300 et `despawnRadius` 350 m) les véhicules restent.
- ✔ Au-delà de 350 m ils disparaissent ; en revenant sous 300 m ils réapparaissent. Pas de clignotement à la frontière.
- ▶ Faire des allers-retours rapides en voiture à la limite des 300–350 m → ✔ pas de spawn/despawn en boucle.

### 3.3 Plusieurs joueurs / plafond global
- ▶ 2 à 3 joueurs dans des zones denses différentes (`/ploadtest 300` à chaque endroit).
- ✔ Le total d'entités persistées ne dépasse pas `maxSpawned` (350).
- ▶ Un joueur se téléporte au milieu d'un parking → ✔ les véhicules les plus proches apparaissent en premier.

### 3.4 Routing buckets
- ▶ Placer un joueur dans un autre bucket (ex. instance d'appartement), générer `/ploadtest 20`.
- ✔ Les véhicules n'apparaissent que pour les joueurs du même bucket.

### 3.5 Anti-doublon
- ▶ Laisser un véhicule perso persistant, s'éloigner (> 350 m, il passe « en données »).
- ▶ Le sortir à nouveau d'un garage/fourrière si qbx_garages le permet.
- ✔ Console : `anti-dupe … persistance transférée` ; en revenant à l'ancien emplacement, **pas** de second exemplaire.
- ▶ Avec un mod menu de test : véhicule d'un autre modèle avec la même plaque → ✔ log `incoherence … refusé`.

### 3.6 Nettoyage
- ▶ `/ploadtest clear` → ✔ « N véhicules de test supprimés », plus aucune entité, lignes supprimées en base.

---

## Phase 4 — Sauvegarde optimisée (write-behind)

Hors jeu : la simulation couvre flush par lots, delta, reprise après échec, véhicule poussé, snapshot refusé (36 tests).

### 4.1 Déclencheurs
Avec `Debug = true`, chaque snapshot affiche `snapshot <id> (<raison>) de <joueur> : bits=N`.
- ▶ Conduire un véhicule persistant, couper le moteur (touche moteur de votre serveur) sans descendre.
  ✔ `snapshot … (engine)`.
- ▶ Descendre du véhicule → ✔ `snapshot … (exit)`.
- ▶ Percuter un mur (plusieurs chocs rapides) → ✔ **un seul** `snapshot … (damage)` ~2,5 s après le dernier choc.
- ▶ Pousser le véhicule à pied (ou le remorquer) puis le laisser → ✔ `snapshot … (request)` quand il s'immobilise.
- ▶ Redescendre sans rien changer → ✔ `bits=1` (seulement les métadonnées, pas les props : delta).

### 4.2 Flush par lots
- ▶ Modifier plusieurs véhicules en < 30 s.
- ✔ Une seule ligne `flush : N véhicule(s), M requête(s) en X ms` toutes les 30 s (pas une écriture par changement).
- ▶ Pendant ce temps, `SELECT updated_at FROM persist_vehicles` → ✔ mis à jour seulement au flush.

### 4.3 Arrêts
- ▶ Garer un véhicule, attendre < 30 s, `stop bluff-persist`.
  ✔ Console : `arrêt : N lot(s) de sauvegarde envoyé(s)` ; position correcte après `start bluff-persist`.
- ▶ Programmer un restart txAdmin dans 2 min. ✔ À T-60 s : `restart planifié dans 60 s : sauvegarde complète`.
  Après le restart : tous les véhicules à leur place, avec leurs dernières modifs.
- ▶ Arrêt du serveur depuis txAdmin → ✔ `arrêt du serveur : sauvegarde`.

### 4.4 Résilience
- ▶ Couper MariaDB 1 min pendant que des véhicules changent, puis la relancer.
  ✔ Console : `flush : échec d'une transaction…` puis, au flush suivant, écriture réussie (aucune perte).

---

## Phase 5 — Déformation

Hors jeu : validation/stockage/suppression de la déformation couverts par la simulation (49 tests).

### 5.1 Sauvegarde
- ▶ Percuter un mur avec un véhicule persistant (avant enfoncé), descendre.
- ✔ Console (debug) : snapshot avec `bits` incluant DEFORM (4) ; en base, une ligne dans `persist_vehicle_deformation`
  au format `5,7,3|i:dx:dy:dz;…` (quelques dizaines de points maximum).
- ▶ Véhicule neuf (jamais touché) → ✔ **aucune** ligne de déformation.

### 5.2 Restauration
- ▶ S'éloigner (> 350 m) puis revenir, ou redémarrer le serveur.
- ✔ Le véhicule réapparaît **enfoncé au même endroit** (forme approximative, cf. limites).
- ✔ F8 (debug) : `déformation passe N : X/Y points à compléter`, convergence en ≤ 10 passes.
- ▶ Véhicule rendu persistant en jeu (sortie de garage / `/persist`), avant enfoncé, `restart bluff-persist` à côté
  → ✔ console : `1 véhicule(s) ré-adopté(s), 0 entité(s) supprimée(s)` ; le véhicule ne disparaît pas, carrosserie intacte.
- ✔ Santé moteur/carrosserie, vitres cassées, portes arrachées, pneus crevés : identiques à l'avant-respawn.
- ✔ Aucun gel/saccade visible pendant la réapplication.

### 5.3 Réparation
- ▶ Réparer le véhicule (mécano / `/fix`), descendre.
- ✔ La ligne `persist_vehicle_deformation` est supprimée au flush suivant ; au respawn, véhicule intact.

### 5.4 Réglages à faire en jeu
- ▶ Comparer avant/après sur 3 modèles (berline, SUV, moto).
- Si la déformation restaurée est trop faible : augmenter `Deformation.damageMultiplier` ; trop forte ou « explosive » :
  le baisser. Ne pas réduire `radius` ni `positionScale` (en dessous, plus aucun effet). Noter les valeurs retenues.
- ▶ Tester `grid = { x = 4, y = 5, z = 2 }` (rapide) et `{ x = 6, y = 9, z = 3 }` (précis) et comparer.

---

## Phase 6 — Sécurité

Hors jeu : la simulation couvre assainissement, taille max, rate limit, réponses non sollicitées,
entrées mal typées, non-propriétaire, téléportation (59 tests).

Les tests ci-dessous demandent un **compte de test** et un outil d'exécution Lua côté client
(console F8 d'un serveur de dev avec `sv_scriptHookAllowed` / menu de dev). **Ne jamais faire sur la prod.**

### 6.1 Événements forgés
- ▶ Depuis un client non admin : `TriggerServerEvent('bluff-persist:server:snapshot', <netId d'un véhicule persistant éloigné>, 'exit', { props = {} })`
  ✔ Ignoré ; si le joueur n'est ni propriétaire ni conducteur : rien en base.
- ▶ Même chose avec `{ props = { plate = '<plaque>', model = <hash>, modEngine = 999 } }` sur son propre véhicule
  ✔ Log `security … props-invalid … invalid:modEngine`.
- ▶ Envoyer 50 snapshots en boucle → ✔ seuls ~8 acceptés ; après 10 rejets en 5 min : log `security:alert` (+ webhook).
- ▶ `TriggerServerEvent('bluff-persist:server:applied', 1, 1)` → ✔ ignoré, aucune erreur console.
- ▶ Vérifier qu'aucun event ne permet de spawn/déplacer/supprimer : relire `server/net.lua` (3 events, aucun ne le fait).

### 6.2 Incohérences
- ▶ Changer la plaque d'un véhicule persistant via un script/menu puis en descendre.
  ✔ Log `security … incoherence … plaque rapportée … ≠ …`, la base garde l'ancienne plaque.
- ▶ Téléporter un véhicule persistant à plus de 250 m (menu admin, véhicule vide).
  ✔ Log `incoherence … téléporté de N m`.

### 6.3 Commandes staff
- ▶ Joueur sans `group.admin` : `/persist`, `/unpersist`, `/ploadtest 10` → ✔ refusées par ox_lib.
- ▶ En admin : chaque commande → ✔ ligne de log `staff:*` (console + `lib.logger` + webhook si configuré).
- ▶ Webhook : `set bluff_persist_webhook "https://discord.com/api/webhooks/..."` dans server.cfg, restart
  ✔ messages regroupés (≤ 1 envoi / 2 s) dans le salon Discord.

---

## Phase 7 — UX, staff, politiques

Hors jeu : exports, menu joueur, panneau staff (permissions, actions), spawn staff, politique « détruit »
(confirmée par l'état serveur), abandon — 77 tests de simulation.

### 7.1 Joueur : « Mes véhicules »
- ▶ Garer 2 véhicules perso à des endroits différents, `/mesvehicules`.
- ✔ Menu ox_lib : nom du modèle, plaque, état (« En jeu » / « Stationné (hors de portée) »), distance.
- ▶ Cliquer sur un véhicule → ✔ point GPS placé, notification.
- ▶ Optionnel : `Commands.myVehiclesKey = 'F7'` → ✔ la touche ouvre le menu (modifiable dans Paramètres > Raccourcis).

### 7.1 bis Notifications bluff-ui
- ▶ `/persist` hors véhicule, puis dans un véhicule → ✔ messages dans le bandeau Bluff (erreur puis succès), pas de notification ox_lib.
- ▶ `/mesvehicules` → clic sur un véhicule → ✔ « point GPS » dans le bandeau Bluff.
- ▶ `stop bluff-ui`, `/persist` hors véhicule → ✔ repli : notification ox_lib. `start bluff-ui`.

### 7.2 Épave conservée / notifications
- ▶ Défaut (`Policies.destroyed = 'keep'`) : faire exploser un véhicule persistant, attendre 1 min.
- ✔ Aucune fourrière, aucune notification : l'épave reste en place ; `/mesvehicules` l'affiche « détruit ».
- ▶ S'éloigner > despawnRadius puis revenir → ✔ l'épave réapparaît dans le même état (pas réparée).
- ▶ La réparer (mécano / `/fix`), descendre → ✔ elle n'est plus affichée « détruit ».
- ▶ Même chose en la coulant au port (`Policies.water = 'keep'`) → ✔ elle reste au fond.
- ▶ Avec `Policies.destroyed = 'impound'` : faire exploser un véhicule (propriétaire connecté).
- ✔ ~30 s plus tard : notification « Votre véhicule … envoyé en fourrière (détruit) », entité retirée,
  `player_vehicles.state = 2`, `garage = impoundlot`, `depotprice = 500`.
- ▶ Le réparer avant les 30 s → ✔ rien ne se passe.
- ▶ Avec `Policies.water = 'impound'` : pousser un véhicule dans l'eau (immersion > 75 %) → ✔ même chose avec « tombé à l'eau ».
- ▶ Tester `Policies.destroyed = 'insurance'` → ✔ retour au garage (`state = 1`), notification « assurance ».

### 7.3 Respawn : position sûre
- ▶ En base, modifier `z` d'un véhicule « en données » à -50 (sous la map), revenir à proximité.
- ✔ Il réapparaît sur la route la plus proche (debug : `position corrigée (sous la map)`), position corrigée en base.
- ▶ Même chose avec une position dans l'océan → ✔ replacé sur la route la plus proche.
- ▶ Véhicule garé sur un pont / parking à étages → ✔ reste à son étage (pas de correction).

### 7.4 Staff : `/pspawn`
- ▶ `/pspawn` → dialogue (modèle, type, persistant, verrouillé, gelé, invincible).
- ▶ `sultan`, persistant + verrouillé → ✔ spawn à 5 m devant, notification avec l'id, porte verrouillée, log `staff:spawn`.
- ▶ `buzzard` (type automatique) → ✔ hélicoptère correct.
- ▶ `nimporte_quoi` → ✔ « Modèle inconnu ».
- ▶ Invincible : tirer dessus → ✔ aucun dégât (À VÉRIFIER après changement de propriétaire réseau : un 2e joueur s'approche seul).

### 7.5 Staff : `/padmin`
- ▶ `/padmin` → ✔ liste des véhicules du chunk, triés par distance, état et flags.
- ▶ « Afficher les 9 chunks autour » → ✔ liste élargie.
- ▶ Sur un véhicule : TP, GPS, Geler (✔ ne bouge plus même percuté), Dégeler, Verrouiller, Fourrière (confirmation), Retirer la persistance, Supprimer (confirmation).
- ✔ Chaque action → log `staff:<action>`.

### 7.6 Staff : `/pdebug`
- ▶ `/pdebug` → ✔ bordures bleues du chunk courant, HUD (chunk, bucket, totaux, file, à sauver),
  étiquettes au-dessus des véhicules : `#id PLAQUE [live|data|queued…]` colorées.
- ▶ `resmon` overlay actif : coût client attendu ~0,1–0,3 ms (boucle de dessin) ; `/pdebug` à nouveau → ✔ retour ≈ 0,00 ms.

### 7.7 Abandon
- ▶ En base : `UPDATE persist_vehicles SET last_interaction = UNIX_TIMESTAMP() - 8*86400 WHERE id = <id>` (véhicule hors de portée), `restart bluff-persist`.
- ✔ ~60 s après le démarrage : `abandon : 1 véhicule(s) traité(s)`, véhicule en fourrière, propriétaire notifié s'il est connecté.

### 7.8 Exports (depuis une autre ressource de test)
```lua
local veh = GetVehiclePedIsIn(GetPlayerPed(src), false)
print(exports['bluff-persist']:IsPersistent(veh))              -- true, id
print(json.encode(exports['bluff-persist']:GetPersistentVehicles('<citizenid>')))
print(exports['bluff-persist']:ForceSave(id))                  -- true (dans un thread)
print(exports['bluff-persist']:SetPersistent(veh, false))      -- true, id
```

---

## Phase 8 — Optimisation finale, profiling

Hors jeu : `./tools/check.sh` → `OK` (luac, luacheck, locales, events, 17 tests unitaires, 79 scénarios).

### 8.1 Profiling
- ▶ `/pprofile` (en jeu ou console serveur).
- ✔ 7 lignes : records/en jeu/file/spawns en cours ; streamer (dernier tick, pire tick, joueurs évalués) ;
  sauvegarde (sales, dernier flush ms/véhicules/requêtes, échecs) ; snapshots ; cache LRU ; spawner ; sécurité.

### 8.2 Charge réaliste (objectif < 0,5 ms serveur)
- ▶ 3 zones × `/ploadtest 400` (1 200 véhicules), 10+ joueurs qui se déplacent (dont véhicules rapides).
- ▶ `resmon 1` pendant 5 min. ✔ `bluff-persist` serveur < 0,5 ms en moyenne ; pics brefs acceptables pendant l'arrivée dans une zone dense.
- ▶ `/pprofile` → ✔ « pire tick » du streamer < 5 ms ; dernier flush < 50 ms.
- ▶ Client au repos (à pied, sans overlay) : ✔ 0,00–0,02 ms.
- ▶ Si au-dessus : `Streaming.tickInterval = 2000`, `maxPerPlayer = 60`, `spawnBudget = 3` ; refaire la mesure et noter les valeurs.

### 8.3 Endurance
- ▶ Laisser tourner 2 h avec des joueurs ; `/pprofile` toutes les 30 min.
- ✔ Cache LRU ≤ `heavyMax` (+ épinglés), aucun échec de flush, « à sauver » revient à ~0 après chaque flush, pas de fuite (records stables hors ajouts).

### 8.4 Restart complet en charge
- ▶ Avec 1 200 véhicules : restart planifié txAdmin.
- ✔ Démarrage : `1200 véhicule(s) persistant(s) chargé(s) en X ms` (X attendu < 500 ms) ; tous les véhicules retrouvés.

### Récapitulatif à renvoyer après la session de test
Pour chaque section : ✔ / ✘ + extrait de log ou capture F8/`resmon`/`/pprofile`. Joindre `config/shared.lua` et `config/server.lua` si modifiés.

---

## Exclusions — shells et intérieurs

Hors jeu : buckets, plages, zones (altitude, boîte, sphère par bucket), purge au démarrage, refus de `/persist`,
pas d'auto-persistance, retrait en entrant dans une zone ou un bucket exclu (92 tests au total).

Préparation : remplir `Config.Exclusions` selon le script de logement (bucket et/ou position des shells).
Au démarrage, la console affiche `exclusions actives : N bucket(s), N plage(s), N zone(s)`.

### E.1 Pas de persistance dans un shell
- ▶ Entrer avec un véhicule perso dans un garage de shell, descendre sans le ranger.
- ✔ Aucune ligne créée dans `persist_vehicles` ; en debug, pas de `auto-persistance`.
- ▶ `/persist` dans le shell → ✔ « Impossible de rendre ce véhicule persistant : zone exclue (shell / intérieur) ».

### E.2 Entrée d'un véhicule déjà persistant
- ▶ Véhicule persistant à l'extérieur, le faire entrer dans le shell (porte du script, téléportation, changement de bucket).
- ✔ Log `exclusion … entré dans « <zone> » : persistance retirée` ; l'entité reste, le script de logement la gère.
- ▶ Ressortir avec, descendre dehors → ✔ redevient persistant (`auto-persistance … true`).

### E.3 Démarrage
- ▶ Ajouter une zone qui englobe un véhicule déjà persistant, redémarrer la ressource.
- ✔ `N persistance(s) obsolète(s) supprimée(s)` ; le véhicule n'est plus géré par VH-Persist.

### E.4 Pas d'effet de bord
- ▶ Hélicoptère persistant en vol à l'altitude maximale habituelle → ✔ toujours persistant (sinon remonter `minZ` ou lui associer un bucket).
- ▶ Véhicules persistants dans le bucket 0 hors zones → ✔ comportement inchangé.

---

## Vérification complète hors jeu (2026-12-01)

`./tools/check.sh` → OK : 17 unitaires, 93 scénarios serveur, 49 tests client, fuzz sur 5 graines, 45 tests SQL sur MariaDB 10.11.

Corrections issues de cette vérification (à re-tester en jeu en priorité) :
- **Snapshot de despawn** : le dernier état demandé au propriétaire réseau avant la suppression était refusé
  (véhicule déjà « en cours de despawn » et propriétaire forcément à plus de 60 m). Il est maintenant accepté
  pour une demande du serveur (propriétaire réseau obligatoire, portée 450 m).
  ▶ S'éloigner d'un véhicule après l'avoir modifié **sans en descendre la dernière fois** (ex. dégâts puis passager qui le quitte),
  ✔ en debug : `snapshot … (request)` au moment du despawn, état complet retrouvé au respawn.
- **Retrait de persistance** (`/unpersist`, panneau, exclusion) : le véhicule est dégelé.
  ▶ `/pspawn` gelé + persistant, puis « Retirer la persistance » → ✔ le véhicule peut de nouveau bouger.
- **Assainissement** : `plate` et `model` sont aussi validés (types et tailles).

---

## Performances resmon (cibles : repos 0.00, actions ≤ 0.02)

Mesures hors jeu et contreparties : `docs/RESMON.md`. En jeu, F8 → `resmon 1`, colonne de `bluff-persist`.
Pour le serveur : `/pprofile` (temps par phase) et le profiler FXServer (`profiler record 500` puis `profiler view`).

### R.1 Client au repos
- ▶ À pied, puis en voiture **non** persistante, puis passager. ✔ `0.00` en permanence.
- ▶ Conducteur d'un véhicule persistant, moteur allumé. ✔ `0.00` (au plus 0.01 ponctuel).

### R.2 Client en action
- ▶ `/ploadtest 400` puis s'éloigner (> 300 m) et revenir au milieu. ✔ ≤ `0.02` pendant le chargement (≈ 10 s pour 80 véhicules).
- ▶ Descendre d'un véhicule accidenté. ✔ pic ≤ `0.02`.
- ▶ Fusillade près de véhicules. ✔ ≤ `0.02`.

### R.3 Serveur
- ▶ 0 joueur, 5 000 véhicules (`/ploadtest` sur plusieurs zones puis déconnexion). ✔ `0.00`.
- ▶ Charge réelle (soirée) : relever `/pprofile` toutes les 15 min.
  ✔ « dernier tick » < 1 ms, file des snapshots modifiés qui revient à 0, aucune alerte.
- ▶ Si le serveur dépasse la cible lors de gros déplacements de groupe : baisser `Streaming.spawnBudget` (4 → 2),
  noter le délai d'apparition observé.

### R.4 Trafic PNJ
- ▶ Trafic activé, serveur chargé : `/pprofile` → ✔ « véhicules PNJ ignorés (anti-dupe) » augmente régulièrement.
- ▶ Voler une voiture PNJ, en descendre → ✔ elle n'est **pas** persistante (disparaît avec le trafic).
- ▶ Sortir un véhicule perso du garage → ✔ toujours auto-persistant ; anti-dupe toujours actif (TESTS.md §3.5).
- ▶ Si le compteur reste à 0 avec du trafic : le natif ne renvoie pas les types attendus → noter la valeur
  (`print(GetEntityPopulationType(veh))` côté serveur sur une voiture PNJ et une voiture de garage).

### R.5 Évaluation incrémentale (joueurs en mouvement)
- ▶ Rouler (> 25 m/s) à travers une zone `/ploadtest 400` puis dans une zone vide.
- ✔ Les véhicules apparaissent toujours avant d'être à portée de vue (≈ 250–300 m), les plus proches d'abord.
- ✔ `/pprofile` : « spawn » (moyenne par tick) nettement inférieur à « véhicules en jeu » hors zone dense.
- ✔ Dans la zone de 400 : jamais plus de `maxPerPlayer` (80) véhicules autour de soi.

## Version 1.1.0 : bonnes pratiques (2026-12-01)

### V.1 Migrations SQL
- ▶ Base vide, `autoInstall = true`, démarrer la ressource → ✔ console « migration SQL 001_tables appliquée » ;
  table `persist_schema` avec une ligne (version 1).
- ▶ Redémarrer la ressource → ✔ aucune migration rejouée, aucune erreur.
- ▶ Base existante (installée avec l'ancien `install.sql`) → ✔ la migration 001 passe sans erreur (`IF NOT EXISTS`).
- ▶ Supprimer les droits CREATE de l'utilisateur SQL → ✔ « démarrage interrompu », la ressource ne tourne pas à moitié.

### V.2 Robustesse et réseau
- ▶ Une erreur dans une tâche de fond (ex. flush) → ✔ un avertissement en console, la tâche continue au cycle suivant.
- ▶ `/pdebug` avec 300 véhicules autour → ✔ pas d'à-coup réseau (envoi latent), overlay mis à jour.
- ▶ Taper `/` dans le chat → ✔ la commande « Mes véhicules » est suggérée avec sa description.

### V.3 Propriétaire
- ▶ Transférer un véhicule persistant à un autre joueur (garage/concession), redémarrer → ✔ le nouveau propriétaire
  le voit dans « Mes véhicules », l'ancien non.

## Version 2.0.0 : corrections de l'audit (2026-12-02)

### A.1 Démarrage et configuration
- ▶ Démarrer le serveur → ✔ `exports['bluff-persist']:GetStatus().ready == true` (console serveur : `lua print(json.encode(exports['bluff-persist']:GetStatus()))` via un script de test).
- ▶ F8 côté client : `config/server.lua` n'est pas téléchargé (absent du cache client de la ressource).
- ▶ Mettre un mauvais nom de colonne dans `Config.Garage` → ✔ « démarrage interrompu » + « INACTIF », `GetStatus().ready == false`. Remettre, redémarrer.
- ▶ `setr qbx:enableVehiclePersistence true` → ✔ avertissement au démarrage. Remettre à `false`.
- ▶ Retirer `add_ace resource.ox_lib command.add_ace allow` → ✔ `/padmin` refusé à un admin (cause connue). Remettre.
- ▶ Base : ✔ `persist_schema` contient les versions 1 et 2 ; `SHOW INDEX FROM persist_vehicles` sans `idx_chunk` ni `idx_citizenid`.

### A.2 Politique « eau »
- ▶ Garer un véhicule persistant à terre, injecter un faux rapport d'immersion (client modifié / debug) → ✔ aucune fourrière.
- ▶ Couler un véhicule au port (mer) → ✔ fourrière après 30 s. Noter le z du véhicule coulé (doit être ≤ `waterMaxZ`).
- ▶ Couler un véhicule dans l'Alamo Sea **sans** `waterZones` → ✔ pas de fourrière ; avec une zone déclarée → ✔ fourrière.

### A.3 Clone de plaque
- ▶ Joueur A : véhicule persistant en jeu. Joueur B (menu de spawn client / executor de test) crée un véhicule du même modèle avec la même plaque, monte et descend.
  ✔ le véhicule de A reste à sa place avec ses mods ; ✔ le clone disparaît ; ✔ log `security … anti-dupe … clone`.
- ▶ Sortie de fourrière d'un véhicule « sorti » absent du monde (garage, côté serveur) → ✔ toujours pris en charge (persistance transférée), sans doublon.
- ▶ Noter `NetworkGetFirstEntityOwner(veh)` : −1/0 pour un véhicule de garage, id joueur pour un véhicule client.

### A.4 Logs et webhook
- ▶ Spammer un event `bluff-persist:server:snapshot` mal formé (client de test) → ✔ au plus ~10 lignes `security` + 1 alerte en 5 min.
- ▶ Joueur nommé `@everyone` qui déclenche un log → ✔ aucun ping sur Discord.

### A.5 Sauvegarde
- ▶ Pendant un flush, rendre une écriture impossible (ex. `ALTER TABLE persist_vehicles MODIFY z FLOAT UNSIGNED` sur une base de TEST avec un véhicule à z négatif) → ✔ les autres véhicules sont sauvés, alerte `save:failed` après 3 essais.
- ▶ `stop bluff-persist` avec des véhicules modifiés → ✔ « arrêt : N transaction(s) de sauvegarde envoyée(s) », positions retrouvées au redémarrage.

## Version 2.1.0 : audit v2 (2026-12-02)

### B.1 Autodiagnostic
- ▶ Après le démarrage, puis après 1 h de jeu chargé : `/pcheck` → ✔ « autodiagnostic : aucune anomalie ».
- ▶ Console serveur : `pcheck` → ✔ même résultat.

### B.2 Démarrage
- ▶ Pendant les premières secondes du démarrage, `/persist` dans un véhicule → ✔ « la persistance n'a pas fini de démarrer ». Quelques secondes plus tard → ✔ fonctionne.

### B.3 Copies de plaque
- ▶ Véhicule persistant **en jeu**. Créer (menu de spawn client / executor de test) un véhicule de même modèle et même plaque → ✔ la copie disparaît en ≤ 20 s, l'original garde sa place et ses mods, log `anti-dupe`.
- ▶ Véhicule persistant **en données** (aucun joueur à côté). Le sortir de la fourrière avec qbx_garages → ✔ persistance transférée au véhicule sorti (log « persistance transférée »), pas de doublon quand on revient à l'emplacement d'origine.
- ▶ Même chose avec un véhicule créé par un autre script serveur sans statebag `vehicleid` → ✔ log « copie non prouvée … spawn reporté », rien n'est supprimé.

### B.4 Eau
- ▶ Couler un véhicule au port puis s'éloigner immédiatement (despawn avant 30 s) → ✔ pas de fourrière ; revenir → le véhicule réapparaît, la politique se réévalue.

### B.5 Arrêt
- ▶ Modifier 20 véhicules, attendre le début d'un flush (`Debug = true` : « flush : … ») et faire `stop bluff-persist` pendant ce flush → ✔ après `start`, toutes les modifications sont là.
- ▶ `restart bluff-persist` pendant que des véhicules apparaissent → ✔ aucun véhicule gelé ou « nu » après le redémarrage.

### B.6 Charge
- ▶ 30+ joueurs actifs : `/pprofile` → ✔ « plus ancien » de la file de snapshots reste sous ~10 s, « refusés » à 0.

## Version 2.2.0 (2026-12-02)

### C.1 Validation de la configuration
- ▶ Mettre `spawnRadus = 150.0` (faute de frappe) dans `Streaming` et `water = 'delet'` dans `Policies`, redémarrer
  → ✔ console : les deux erreurs listées (`clé inconnue « spawnRadus »`, `Policies.water : « delet » invalide`)
  et « configuration invalide … INACTIF » ; aucun véhicule ne spawne, `/padmin` ne répond pas.
- ▶ Corriger, redémarrer → ✔ démarrage normal, `/pcheck` sans anomalie.

### C.2 Plafond global
- ▶ `Streaming.maxSpawned` bas (ex. 30), 3 joueurs dans 3 parkings remplis → ✔ jamais plus de 30 véhicules en jeu.
- ▶ Un des joueurs s'éloigne (ses véhicules disparaissent) → ✔ les autres voient de nouveaux véhicules apparaître en quelques secondes.

### C.3 Course sortie de garage
- ▶ Véhicule persistant « en données » ; se placer à ~120 m et le sortir de la fourrière (qbx_garages) en s'approchant aussitôt
  → ✔ un seul véhicule à l'arrivée (celui du garage), log « sorti du garage pendant son spawn » si la course a eu lieu.

### C.4 Resmon réel (référence : docs/RESMON.md)
- ▶ Serveur avec 40+ joueurs, majoritairement immobiles (RP) : `resmon` → ✔ `bluff-persist` affiche `0.00` côté serveur la plupart du temps, pics ≤ `0.02`.
- ▶ Noter les valeurs observées dans docs/RESMON.md (colonne « en jeu ») pour comparer au simulateur.

## Version 2.2.1 (2026-12-02)

### D.1 Chargement client
- ▶ Se connecter, ouvrir F8 → ✔ aucune erreur `bluff-persist` (en particulier pas de `global 'os'`
  ni de `module 'client.snapshot' not found`).
- ▶ `/mesvehicules` → ✔ le menu s'ouvre (preuve que les modules client sont chargés).

## Version 3.0.0 (2026-12-03)

### D.4 Verrou et moteur après éloignement
- ▶ Véhicule perso persistant, **déverrouillé**, moteur **allumé**, descendre. S'éloigner > despawnRadius
  (350 m) puis revenir.
- ✔ Portières toujours ouvertes (on monte sans clé « verrouillé »), moteur qui tourne.
- ▶ Même chose verrouillé, moteur coupé → ✔ verrouillé, moteur éteint.
- ▶ `restart bluff-persist` à côté d'un véhicule ouvert moteur allumé → ✔ même résultat.
- ▶ Revenir 5 fois de suite (> 350 m aller-retour) → ✔ jamais figé : on démarre et roule aussitôt.
- ▶ `/padmin` → geler un véhicule, s'éloigner puis revenir → ✔ toujours gelé ; le dégeler → ✔ roule.

## Version 2.2.2 (2026-12-02)

### D.2 Clés après respawn
- ▶ Véhicule perso persistant, verrouillé. `restart bluff-persist` (ou s'éloigner > despawnRadius puis revenir).
- ✔ Le propriétaire déverrouille et démarre son véhicule sans `/addkeys` ni message « pas les clés ».
- ▶ Se déconnecter, faire réapparaître le véhicule avec un autre joueur, se reconnecter → ✔ même résultat.
- ▶ Un autre joueur (non propriétaire) essaie → ✔ il n'a pas les clés.
- ▶ Ranger ce véhicule dans un garage qbx_garages → ✔ accepté, persistance retirée (log `garage:garaged`).

### D.3 Connexion d'un joueur
- ▶ Se connecter avec la console serveur ouverte → ✔ aucune `SCRIPT ERROR … invalid entity` de bluff-persist.
