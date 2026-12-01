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
