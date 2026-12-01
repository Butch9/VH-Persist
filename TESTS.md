# qbx_persistence — Checklists de tests en jeu

Toutes les checklists, phase par phase, pour la future session de test.
Avant de commencer : `Debug = true` dans `config.lua`, console serveur et F8 ouvertes.
Notation : **▶** action/commande · **✔** résultat attendu.

---

## Phase 2 — Noyau (sauvegarde/restauration + restart)

### 2.1 Démarrage
- ▶ `ensure qbx_persistence` (après ox_lib, oxmysql, qbx_core, qbx_vehicles, qbx_garages)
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
- ▶ Garer 2 véhicules persistants (1 perso, 1 staff) près de soi. `restart qbx_persistence`.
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
- ▶ S'éloigner à plus de 200 m d'un véhicule persistant.
- ✔ L'entité disparaît (vérifier avec un autre joueur ou un outil d'entités), la position est sauvegardée.
- ▶ Revenir à moins de 150 m → ✔ il réapparaît avec ses props.

---

## Phase 3 — Streaming par chunks

Hors jeu : `./tools/check.sh` lance une simulation serveur (400 véhicules, plafonds,
hystérésis, anti-dupe) — 24 tests doivent passer.

### 3.1 Test de charge : 400 véhicules dans un chunk
- ▶ En admin, sur un grand parking plat : `/ploadtest 400`
- ✔ Notification « 400 véhicules de test générés (X ms) ».
- ✔ Les véhicules apparaissent **progressivement** (≈ 40/s), les plus proches d'abord, sans freeze client.
- ✔ Au plus `maxPerPlayer` (80) véhicules en jeu autour de vous.
- ▶ Ouvrir `resmon` → ✔ `qbx_persistence` < 0,5 ms serveur, ≈ 0,00–0,02 ms client une fois le spawn fini.
- ▶ Ouvrir la console serveur avec `Debug = true` → ✔ pas de message d'échec `apply … échec`.

### 3.2 Hystérésis et despawn
- ▶ S'éloigner lentement : à ~170 m (entre 150 et 200 m) les véhicules restent.
- ✔ Au-delà de 200 m ils disparaissent ; en revenant sous 150 m ils réapparaissent. Pas de clignotement à la frontière.
- ▶ Faire des allers-retours rapides en voiture à la limite des 150–200 m → ✔ pas de spawn/despawn en boucle.

### 3.3 Plusieurs joueurs / plafond global
- ▶ 2 à 3 joueurs dans des zones denses différentes (`/ploadtest 300` à chaque endroit).
- ✔ Le total d'entités persistées ne dépasse pas `maxSpawned` (350).
- ▶ Un joueur se téléporte au milieu d'un parking → ✔ les véhicules les plus proches apparaissent en premier.

### 3.4 Routing buckets
- ▶ Placer un joueur dans un autre bucket (ex. instance d'appartement), générer `/ploadtest 20`.
- ✔ Les véhicules n'apparaissent que pour les joueurs du même bucket.

### 3.5 Anti-doublon
- ▶ Laisser un véhicule perso persistant, s'éloigner (> 200 m, il passe « en données »).
- ▶ Le sortir à nouveau d'un garage/fourrière si qbx_garages le permet.
- ✔ Console : `anti-dupe … persistance transférée` ; en revenant à l'ancien emplacement, **pas** de second exemplaire.
- ▶ Avec un mod menu de test : véhicule d'un autre modèle avec la même plaque → ✔ log `incoherence … refusé`.

### 3.6 Nettoyage
- ▶ `/ploadtest clear` → ✔ « N véhicules de test supprimés », plus aucune entité, lignes supprimées en base.
