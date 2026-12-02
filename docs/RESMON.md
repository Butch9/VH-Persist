# Simulation resmon — qbx_persistence

> Estimation **hors jeu**, reproductible avec `lua5.4 tools/resmon_sim.lua`. Ce n'est pas le resmon de FiveM.
> La seule mesure qui fera foi est celle en jeu (TESTS.md, section « Performances resmon »).

## Cibles demandées
- **Repos** : `0.00` affiché en toutes circonstances, soit moins de 0,005 ms par image.
- **Actions** : pics ≤ `0.02`. Mesurés ici comme la pire moyenne glissante sur 1 s, ce qui s'approche de ce qu'affiche resmon.

## Résultats (version 2.2.0, ms par image à 60 i/s)

| Côté | Scénario | Type | Moyenne | Pire 1 s | Pire image | Cible |
|---|---|---|---:|---:|---:|:---:|
| client | Joueur à pied, rien ne se passe | repos | 0.000 | **0.000** | 0.000 | ✅ |
| client | Conduite d'un véhicule persistant | repos | 0.000 | **0.000** | 0.003 | ✅ |
| client | Fusillade : 60 événements de dégâts/s | action | 0.003 | **0.003** | 0.020 | ✅ |
| client | Arrivée dans un parking : 80 véhicules à appliquer | action | 0.007 | **0.011** | 0.084 | ✅ |
| client | Réapparition de 10 véhicules déformés | action | 0.003 | **0.018** | 0.202 | ✅ |
| client | Sortie d'un véhicule accidenté (snapshot + déformation) | action | 0.001 | **0.004** | 0.217 | ✅ |
| serveur | Serveur sans joueur, 5 000 véhicules en données | repos | 0.000 | **0.003** | 0.016 | ✅ |
| serveur | 64 joueurs immobiles, ≈ 350 véhicules en jeu | repos | 0.002 | **0.004** | 0.046 | ✅ |
| serveur | 64 joueurs immobiles + trafic PNJ (400 en circulation, 6 créés/supprimés par seconde) | repos | 0.002 | **0.004** | 0.049 | ✅ |
| serveur | Un joueur arrive dans un parking de 400 véhicules | action | 0.004 | **0.014** | 0.255 | ✅ |
| serveur | Flush de 350 véhicules modifiés | action | 0.001 | **0.019** | 0.855 | ✅ |
| serveur | 20 joueurs descendent de leur véhicule dans la même seconde | action | 0.007 | **0.012** | 0.182 | ✅ |
| serveur | Restart planifié txAdmin (300 véhicules en jeu) | action | 0.005 | **0.014** | 0.165 | ✅ |
| serveur | **Stress** : 64 joueurs qui roulent en permanence au milieu de 5 000 véhicules | stress | 0.032 | 0.069 | 0.530 | ❌ |

Cibles : repos < 0,005 sur la pire seconde (affiché `0.00`), actions ≤ 0,02. Deux passes complètes
donnent les mêmes valeurs à quelques pourcents près (voir « Méthode »).

### Évolution depuis le rapport précédent
- **Au repos, serveur** : la pire seconde avec 64 joueurs passe de 0,010–0,016 (selon l'exécution)
  à 0,004, et de 0,013–0,021 à 0,004 avec le trafic. Causes corrigées :
  - plafond global de véhicules en jeu atteint : les ré-évaluations forcées triaient encore les
    candidats pour rien (`evalPlayer` s'arrête désormais tout de suite, et les joueurs bloqués
    sont ré-évalués dès qu'une place se libère) ;
  - balayage anti-doublon : il part des plaques non persistantes suivies (souvent aucune) au lieu
    des 350 véhicules en jeu ;
  - reconstruction de l'index anti-doublon : toutes les 10 min au lieu de 90 s, par 8 véhicules
    toutes les 100 ms (et les véhicules créés pendant la reconstruction ne sont plus perdus) ;
  - vérification d'abandon : 40 véhicules par 100 ms au lieu de 200 (serveur vide : 0,009 → 0,003) ;
  - tranches du streamer plus fines (0,04 ms) et réparties sur 95 % de l'intervalle ;
  - liste des joueurs tenue à jour par événement au lieu d'être reconstruite à chaque tick.
- **Stress** : classé à part (`stress`). Il reste hors cible (voir « Lecture ») et n'entre pas dans le
  verdict global du simulateur, mais il est toujours mesuré et affiché.

## Lecture
- **Client : objectif atteint.** Au repos, la ressource n'a aucune tâche active : `0.00` exact. Toutes les actions mesurées restent sous `0.02`.
- **Serveur au repos : objectif atteint** dans les trois scénarios (pire seconde ≈ 0,004).
- **Serveur, actions courantes** (parking, flush, rafale de sorties, restart) : dans la cible.
- **Stress (64 conducteurs en permanence dans des zones denses) :** hors cible. Environ 60 % du coût vient des créations et suppressions d'entités (≈ 15 spawns/s × 80 µs, toutes étapes comprises) et 35 % du tick du streamer. Le serveur doit créer et supprimer des centaines d'entités par seconde ; 0,02 ms par image ne laisse que 1,2 ms de CPU par seconde. On ne peut pas descendre plus bas sans faire apparaître les véhicules en retard. Le réglage pour arbitrer est `Streaming.spawnBudget` (voir plus bas).
- **Machine de test :** Xeon 2,1 GHz partagé. Un serveur ou un PC de jeu récent exécute le Lua environ deux fois plus vite, donc les valeurs réelles devraient être plus basses.

## Méthode
- Le code réel du script tourne sur un runtime FiveM simulé (`tools/sim/`).
- **Mesure reproductible.** Le temps CPU réel d'une machine partagée a des pointes aléatoires de
  0,3 à 1 ms (autres processus, hyperviseur) sans rapport avec le script : une seule pointe dans une
  seconde ajoute 0,008 à la « pire seconde », soit plus que la cible au repos. Chaque scénario est donc
  mesuré en deux temps :
  1. 3 exécutions au temps réel : le **meilleur** temps Lua total (une pointe ne fait qu'ajouter du
     temps, le minimum est l'estimation la moins bruitée) ; médiane des natifs et allocations ;
  2. 1 exécution qui **compte les instructions Lua** image par image (crochet de comptage,
     identique d'une exécution à l'autre) : elle répartit ce temps dans les images.
     coût(image) = instructions de l'image × (temps total ÷ instructions totales) + natifs + allocations.
  Avant cette méthode, la pire seconde au repos variait de 0,008 à 0,024 d'une exécution à l'autre
  pour le même code ; elle varie maintenant de quelques pourcents.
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
| Scan de toutes les plaques du serveur (`GetAllVehicles`) à chaque spawn | Index incrémental tenu par `entityCreated`/`entityRemoved`, reconstruit en tâche de fond toutes les ~10 min (8 véhicules / 100 ms) |
| Tick du streamer exécuté d'un bloc toutes les 1,5 s | Découpé en tranches de 0,04 ms réparties sur 95 % de l'intervalle (`Streaming.sliceBudgetMs`) |
| Liste des joueurs et index par chunk reconstruits à chaque tick | Tenus par événements ; joueurs immobiles relus un tick sur deux |
| Tri complet des candidats au spawn | Sélection bornée des 16 plus proches ; file de spawn limitée à ~2 s de capacité |
| Ré-évaluation forcée des joueurs synchronisée (pic toutes les 60 s) | Calée sur l'id du joueur : toujours étalée |
| Spawns illimités autour d'un joueur (40/s) | 8/s par joueur (`Streaming.maxSpawnsPerPlayerPerSecond`) : charge client lissée |
| Flush de sauvegarde d'un bloc | Découpé (200 véhicules/s) |
| Réapplications de déformation simultanées | Une à la fois |
| Évaluation d'un joueur en mouvement : parcours de tous les véhicules des chunks à portée | Incrémentale : compteurs par chunk (véhicules en données / en jeu) ; seuls les véhicules « en données » des cellules de 50 m qui touchent le cercle de spawn sont parcourus ; comptage exact des véhicules en jeu seulement si le plafond par joueur peut être atteint. Phase « spawn » du tick : −35 % environ |
| Ré-évaluations forcées avec plafond global atteint (tri inutile des candidats) | Arrêt immédiat ; joueurs bloqués ré-évalués dès qu'une place se libère |
| Balayage anti-doublon sur tous les véhicules en jeu | Sur les seules plaques non persistantes suivies |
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
| `Streaming.sliceBudgetMs` (0.04) | tick moins découpé (pire seconde au repos plus haute) |
| `Streaming.coldPollEvery` (8) | moins de lectures des véhicules garés, despawn et détection plus lents |
| `Save.fullIngestPerSecond` (2) | écriture plus rapide des changements, pics plus hauts lors des rafales |
| `Save.requestsPerSecond` (6) | demandes de snapshot plus rapides par joueur, charge client plus haute |
