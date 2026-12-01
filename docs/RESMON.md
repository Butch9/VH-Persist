# Simulation resmon — qbx_persistence

> Estimation **hors jeu**, reproductible avec `lua5.4 tools/resmon_sim.lua`. Ce n'est pas le resmon de FiveM.
> La seule mesure qui fera foi est celle en jeu (TESTS.md, section « Performances resmon »).

## Cibles demandées
- **Repos** : `0.00` affiché en toutes circonstances, soit moins de 0,005 ms par image.
- **Actions** : pics ≤ `0.02`. Mesurés ici comme la pire moyenne glissante sur 1 s, ce qui s'approche de ce qu'affiche resmon.

## Résultats (médiane de 3 exécutions, ms par image à 60 i/s)

| Côté | Scénario | Type | Avant | Après (moyenne) | Après (pire 1 s) | Cible |
|---|---|---|---:|---:|---:|:---:|
| client | Joueur à pied, rien ne se passe | repos | 0.000 | 0.000 | **0.000** | ✅ |
| client | Conduite d'un véhicule persistant | repos | 0.000 | 0.000 | **0.000** | ✅ |
| client | Fusillade : 60 événements de dégâts/s | action | 0.009 | 0.003 | **0.008** | ✅ |
| client | Arrivée dans un parking : 80 véhicules à appliquer | action | 0.046 | 0.007 | **0.012** | ✅ |
| client | Réapparition de 10 véhicules déformés | action | 0.021 | 0.003 | **0.017** | ✅ |
| client | Sortie d'un véhicule accidenté (snapshot + déformation) | action | 0.004 | 0.001 | **0.004** | ✅ |
| serveur | Serveur sans joueur, 5 000 véhicules en données | repos | 0.009 | 0.000 | **0.005** | ✅ |
| serveur | 64 joueurs immobiles, ≈ 350 véhicules en jeu | repos | 0.048 | **0.003** | 0.010 | ⚠️ |
| serveur | 64 joueurs immobiles + trafic PNJ (400 en circulation, 6 créés/supprimés par seconde) | repos | 0.030 | 0.003 | 0.013–0.021 | ⚠️ |
| serveur | Un joueur arrive dans un parking de 400 véhicules | action | 0.048 | 0.004 | **0.014** | ✅ |
| serveur | Flush de 350 véhicules modifiés | action | 0.015 | 0.001 | **0.010** | ✅ |
| serveur | 20 joueurs descendent de leur véhicule dans la même seconde | action | 0.090 | 0.011 | **0.023** | ⚠️ |
| serveur | Restart planifié txAdmin (300 véhicules en jeu) | action | 1.504 | 0.005 | **0.022** | ⚠️ |
| serveur | **Stress** : 64 joueurs qui roulent en permanence au milieu de 5 000 véhicules | stress | 0.914 | 0.037 | 0.079 | ❌ |

La colonne « Avant » est la version d'avant ce travail (commit `d639995` ; pour la ligne trafic : avant l'optimisation du trafic), mesurée avec le même simulateur. ⚠️ signifie à la limite de la cible, dans la marge d'erreur de la mesure, qui varie d'environ ±20 % d'une exécution à l'autre.

## Lecture
- **Client : objectif atteint.** Au repos, la ressource n'a aucune tâche active : `0.00` exact. Toutes les actions mesurées restent sous `0.02`.
- **Serveur au repos :** en moyenne 0,003, donc `0.00` affiché. Avec 64 joueurs et 350 véhicules en jeu, une seconde isolée peut monter vers 0,01.
- **Serveur, actions courantes** (parking, flush, rafale de sorties, restart) : dans la cible ou à sa limite.
- **Stress (64 conducteurs en permanence dans des zones denses) :** hors cible. Environ 60 % du coût vient des créations et suppressions d'entités (≈ 15 spawns/s × 80 µs, toutes étapes comprises) et 35 % du tick du streamer, déjà réduit par l'évaluation incrémentale. Le serveur doit créer et supprimer des centaines d'entités par seconde. Chaque spawn coûte environ 50 µs, et 0,02 ms par image ne laisse que 1,2 ms de CPU par seconde. On ne peut pas descendre plus bas sans faire apparaître les véhicules en retard. Le réglage pour arbitrer est `Streaming.spawnBudget` (voir plus bas).
- **Machine de test :** Xeon 2,1 GHz partagé. Un serveur ou un PC de jeu récent exécute le Lua environ deux fois plus vite, donc les valeurs réelles devraient être plus basses.

## Méthode
- Le code réel du script tourne sur un runtime FiveM simulé (`tools/sim/`).
- Coût d'une image = temps CPU Lua du script + natifs comptés × 0,5 µs + mémoire allouée par le script × 2 ns/octet (coût du ramasse-miettes).
  - Le temps passé dans les natifs simulés n'est pas compté, ni le surcoût de l'instrumentation (étalonné au démarrage).
  - `NATIVE_US=1.0` refait la mesure avec des natifs deux fois plus chers : les conclusions restent les mêmes.
- Une image = 1/60 s. « Pire 1 s » = la pire moyenne glissante sur 60 images.
- Outils de diagnostic (variables d'environnement) :
  - `HOTSPOTS=1` : lignes de code les plus coûteuses ;
  - `PEAKS=1` : coût par tâche ;
  - `PHASES=1` : coût par phase du streamer ;
  - `TIMELINE=1` : coût par tranche de 250 ms ;
  - `RUNS`, `RESMON_OUT` : nombre d'exécutions, fichier de rapport.

## Ce qui a été optimisé
| Avant | Après |
|---|---|
| Chaque snapshot reçu était assaini et sérialisé en JSON canonique (≈ 0,25 ms) | Empreinte rapide (≈ 0,03 ms) : un snapshot inchangé ne coûte presque rien |
| Snapshot demandé au client à chaque despawn et pour tous les véhicules au restart | Seulement pour les véhicules **utilisés** depuis leur dernier snapshot (`Save.despawnSnapshot = 'active'`) |
| Snapshots traités dès leur arrivée | File : inchangés immédiats, modifiés à 2/s (`Save.fullIngestPerSecond`) ; demandes étalées par joueur (6/s) |
| Tous les véhicules en jeu relus à chaque tick (4 natifs chacun) | Véhicules en mouvement : à chaque tick. Garés : 1 lecture (position) un tick sur 8, par tranches |
| Distance au joueur recalculée pour chaque véhicule | Uniquement si le véhicule ou un joueur a bougé ; préfiltre par chunks proches |
| Scan de toutes les plaques du serveur (`GetAllVehicles`) à chaque spawn | Index incrémental tenu par `entityCreated`/`entityRemoved`, reconstruit en tâche de fond toutes les ~90 s |
| Tick du streamer exécuté d'un bloc toutes les 1,5 s | Découpé en tranches de 0,08 ms réparties sur l'intervalle (`Streaming.sliceBudgetMs`) |
| Liste des joueurs et index par chunk reconstruits à chaque tick | Tenus par événements ; joueurs immobiles relus un tick sur deux |
| Tri complet des candidats au spawn | Sélection bornée des 16 plus proches ; file de spawn limitée à ~2 s de capacité |
| Ré-évaluation forcée des joueurs synchronisée (pic toutes les 60 s) | Calée sur l'id du joueur : toujours étalée |
| Spawns illimités autour d'un joueur (40/s) | 8/s par joueur (`Streaming.maxSpawnsPerPlayerPerSecond`) : charge client lissée |
| Flush de sauvegarde d'un bloc | Découpé (200 véhicules/s) |
| Réapplications de déformation simultanées | Une à la fois |
| Évaluation d'un joueur en mouvement : parcours de tous les véhicules des chunks à portée | Incrémentale : compteurs par chunk (véhicules en données / en jeu) ; seuls les véhicules « en données » des cellules de 50 m qui touchent le cercle de spawn sont parcourus ; comptage exact des véhicules en jeu seulement si le plafond par joueur peut être atteint. Phase « spawn » du tick : −35 % environ |
| Plaques de tout le trafic PNJ suivies (2 lectures différées par véhicule créé) | Trafic ignoré via `GetEntityPopulationType` (`AntiDupe.ignorePopulationTypes`) : pire seconde 0,030 → 0,014 avec trafic dense |

## Contreparties (comportements volontairement plus lents)
- **Dense parking :** 80 véhicules à proximité apparaissent en environ 10 s au lieu de 2 s (les plus proches d'abord).
- **Despawn :** un véhicule garé qui sort de la zone d'un joueur peut rester en jeu jusqu'à ~12 s de plus.
- **Bucket changé sans déplacement :** il peut falloir jusqu'à ~48 s pour qu'un véhicule garé dont le bucket change sur place soit détecté (exclusion des shells). C'est rare : une téléportation déplace aussi le véhicule.
- **Rafale de modifications :** une rafale de snapshots modifiés est écrite à 2 par seconde. Rien n'est perdu : la file est vidée à l'arrêt de la ressource et avant un restart txAdmin.

## Réglages
| Paramètre | Effet si on l'augmente |
|---|---|
| `Streaming.spawnBudget` (4) | plus de spawns simultanés sur le serveur : apparition plus rapide en charge, pics plus hauts |
| `Streaming.maxSpawnsPerPlayerPerSecond` (8) | apparition plus rapide autour d'un joueur, charge client plus haute (≈ 0,0015 ms par unité) |
| `Streaming.sliceBudgetMs` (0.08) | tick moins découpé |
| `Streaming.coldPollEvery` (8) | moins de lectures des véhicules garés, despawn et détection plus lents |
| `Save.fullIngestPerSecond` (2) | écriture plus rapide des changements, pics plus hauts lors des rafales |
| `Save.requestsPerSecond` (6) | demandes de snapshot plus rapides par joueur, charge client plus haute |
