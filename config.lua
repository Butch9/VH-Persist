--[[
    qbx_persistence — configuration
    ================================
    Ce fichier est PARTAGÉ (serveur + client) : n'y mettez aucun secret.
    Le webhook Discord se règle via une convar serveur (voir section Logs).

    Toutes les distances sont en mètres, les durées en millisecondes
    sauf mention contraire (« s » = secondes, « j » = jours).
]]

return {
    -- Logs de debug détaillés (console serveur + F8 client). À couper en production.
    Debug = false,

    -- Langue : 'fr', 'en', ou 'auto' (= convar ox:locale, FR si absente).
    Locale = 'fr',

    ---------------------------------------------------------------------------
    -- Adaptateurs (dossier bridge/). Changer une ressource externe = changer
    -- le nom ici (et, si besoin, écrire un adaptateur dans bridge/<catégorie>/).
    ---------------------------------------------------------------------------
    Bridge = {
        framework = 'qbx',             -- qbx
        garage    = 'qbx_garages',     -- qbx_garages | none
        keys      = 'qbx_vehiclekeys', -- qbx_vehiclekeys | none
        fuel      = 'ox_fuel',         -- ox_fuel | native (natif GTA)
        mileage   = 'none',            -- none (adaptateur vide, à écrire si besoin)
        logs      = 'ox_lib',          -- ox_lib (lib.logger + webhook) | none (console)
    },

    ---------------------------------------------------------------------------
    -- Table des véhicules joueurs (qbx_vehicles). À VÉRIFIER sur votre serveur.
    ---------------------------------------------------------------------------
    Garage = {
        table = 'player_vehicles',
        columns = {
            id         = 'id',
            citizenid  = 'citizenid',
            plate      = 'plate',
            model      = 'vehicle',     -- nom du modèle (ex. 'sultan')
            state      = 'state',
            garage     = 'garage',
            depotPrice = 'depotprice',
        },
        -- Valeurs de la colonne state (enum VehicleState de qbx_garages).
        states = { out = 0, garaged = 1, impounded = 2 },
        -- Nom du garage « fourrière » utilisé lors d'un envoi en fourrière.
        impoundGarage = 'impoundlot',
        -- Durée de cache de l'état garage d'un véhicule (s). Les vérifications
        -- critiques (anti-dupe) forcent toujours une lecture fraîche.
        stateCacheTtl = 30,
    },

    Keys = {
        -- Donner les clés au propriétaire (s'il est connecté) quand son véhicule
        -- réapparaît. À VÉRIFIER selon votre version de qbx_vehiclekeys.
        giveToOwnerOnSpawn = false,
    },

    Database = {
        -- Applique au démarrage les migrations SQL manquantes (sql/migrations/, table persist_schema).
        autoInstall = true,
    },

    ---------------------------------------------------------------------------
    -- Découpage spatial
    ---------------------------------------------------------------------------
    Chunks = {
        -- Taille d'un chunk (carré). Doit être >= Streaming.despawnRadius pour
        -- que seuls les 8 chunks voisins soient examinés.
        size = 250.0,
        -- Grille fine (m) à l'intérieur d'un chunk, pour l'évaluation des joueurs en
        -- mouvement : seules les cellules qui touchent le cercle de spawn sont parcourues.
        cellSize = 50.0,
    },

    ---------------------------------------------------------------------------
    -- Streaming par proximité
    ---------------------------------------------------------------------------
    Streaming = {
        tickInterval       = 1500,  -- lecture des positions joueurs (1000–2000 conseillé)
        -- Le travail d'un tick est découpé en tranches de N ms de CPU, réparties sur
        -- l'intervalle : pas de pic visible dans resmon. 0.08 ≈ 0,005 ms affiché au repos.
        sliceBudgetMs      = 0.08,
        spawnRadius        = 150.0, -- un véhicule apparaît si un joueur est plus près que ça
        despawnRadius      = 200.0, -- …et disparaît si plus aucun joueur n'est plus près que ça (hystérésis)
        moveThreshold      = 40.0,  -- un joueur qui a bougé de moins que ça n'est pas ré-évalué (spawn à 150 m : marge suffisante)
        forceEvalEvery     = 40,    -- ré-évaluation forcée tous les N ticks par joueur (filet de sécurité, étalée)
        queueInterval      = 100,   -- fréquence de traitement de la file de spawn
        spawnBudget        = 4,     -- spawns max par passage de la file (tous joueurs confondus)
        -- Spawns max par seconde autour d'un même joueur : son client applique les props de
        -- chaque véhicule qui apparaît (≈ 0,05–0,1 ms chacun). 8/s ≈ 0,01–0,015 ms resmon client.
        maxSpawnsPerPlayerPerSecond = 8,
        -- Véhicules garés : position relue un tick sur N (les véhicules en mouvement : à chaque tick)
        coldPollEvery      = 8,
        maxInflight        = 8,     -- spawns simultanés en cours (attente d'application)
        maxSpawned         = 350,   -- plafond global d'entités persistées en jeu
        maxPerPlayer       = 80,    -- plafond autour d'un même joueur (les plus proches d'abord)
        ownerWaitTimeout   = 5000,  -- attente d'un propriétaire réseau après création
        applyTimeout       = 6000,  -- attente de l'acquittement d'application des props
        applyRetries       = 3,     -- essais avant abandon (despawn + nouvel essai plus tard)
        retryDelay         = 15000, -- délai avant de retenter un spawn échoué
        collisionTimeout   = 8000,  -- (client) attente du chargement de la collision du sol
    },

    ---------------------------------------------------------------------------
    -- Sauvegarde
    ---------------------------------------------------------------------------
    Save = {
        -- Rendre persistant automatiquement un véhicule possédé (player_vehicles,
        -- état « sorti ») quand son conducteur en descend.
        autoPersistOwned  = true,
        snapshotTimeout   = 2500,  -- attente d'un snapshot demandé à un client
        restoreEngineState = false, -- rallumer le moteur au respawn s'il tournait

        -- Write-behind : les changements sont regroupés et écrits toutes les N secondes
        -- (+ flush complet à l'arrêt de la ressource et aux arrêts/restarts txAdmin).
        flushInterval = 30, -- s

        -- Déclencheurs côté client
        engineCheckInterval = 1000, -- vérif « moteur coupé », UNIQUEMENT en conduisant un véhicule persistant
        damageDebounce      = 2500, -- regroupe les dégâts successifs en un seul snapshot

        -- Snapshot demandé au propriétaire réseau quand un véhicule disparaît par éloignement
        -- (et au restart planifié txAdmin) :
        --   'active' : seulement s'il a été utilisé (déplacé, conduit) depuis son dernier snapshot
        --              → un véhicule resté garé ne coûte rien (recommandé)
        --   'always' : toujours ; 'never' : jamais (seul l'état lu par le serveur est sauvé)
        despawnSnapshot = 'active',
        -- Demandes de snapshot max par seconde et par joueur (étale la charge client)
        requestsPerSecond = 6,
        -- Snapshots MODIFIÉS traités par seconde côté serveur (les inchangés sont immédiats).
        -- Une rafale est lissée dans le temps au lieu de créer un pic.
        fullIngestPerSecond = 2,
    },

    ---------------------------------------------------------------------------
    -- Dégâts visuels (déformation de carrosserie)
    -- Aucun natif ne lit/écrit la déformation directement : on échantillonne
    -- GetVehicleDeformationAtPos sur une grille de points posée sur la boîte
    -- englobante du modèle, puis on la ré-applique avec SetVehicleDamage.
    -- C'est une APPROXIMATION (voir README, « Limites »).
    ---------------------------------------------------------------------------
    Deformation = {
        enabled = true,
        -- Points par axe (largeur, longueur, hauteur) ; seuls les points de la
        -- surface de la boîte sont utilisés : 5 x 7 x 3 = 90 points.
        -- Plus de points = plus précis mais snapshot/stockage plus lourds.
        grid = { x = 5, y = 7, z = 3 },
        inset = 0.85,      -- points ramenés à 85 % de la boîte (évite le vide hors carrosserie)
        threshold = 0.04,  -- déformation ignorée en dessous (m) : compression
        decimals = 2,      -- arrondi des valeurs stockées : compression
        -- Réapplication (client) : passes successives jusqu'à atteindre la cible
        maxPasses = 6,
        passDelay = 50,         -- ms entre deux passes
        tolerance = 0.8,        -- une passe suffit si 80 % de la cible est atteinte
        damageMultiplier = 300.0, -- force de SetVehicleDamage par mètre de déformation manquante (À RÉGLER en jeu)
        radius = 0.6,           -- rayon de SetVehicleDamage (À RÉGLER en jeu)
        maxChars = 4096,        -- taille max acceptée par le serveur
    },

    ---------------------------------------------------------------------------
    -- Gestion du monde
    -- Actions possibles :
    --   'impound'   fourrière (player_vehicles.state = fourrière + frais), entité retirée
    --   'insurance' assurance : retour au dernier garage (state = rangé), entité retirée
    --   'keep'      le véhicule reste en place (épave / dans l'eau)
    --   'delete'    retire seulement la persistance et l'entité (player_vehicles inchangé :
    --               le véhicule reste « sorti » pour qbx_garages)
    -- Pour un véhicule staff (sans propriétaire), impound/insurance = suppression.
    ---------------------------------------------------------------------------
    ---------------------------------------------------------------------------
    -- Exclusions (shells de logement, intérieurs, instances…)
    -- Dans une zone exclue, AUCUN véhicule n'est persistant :
    --   - pas d'auto-persistance, /persist et SetPersistent refusés ;
    --   - un véhicule persistant qui y entre (conduit, téléporté, changé de
    --     bucket) perd sa persistance : l'entité reste, c'est le script de
    --     logement/garage qui la gère (rangement, suppression à la sortie…) ;
    --   - au démarrage, les véhicules enregistrés dans une zone exclue sont retirés.
    -- À REMPLIR selon votre script de logement (où et dans quel bucket il crée les shells).
    ---------------------------------------------------------------------------
    Exclusions = {
        -- Routing buckets exclus, un par un.
        buckets = {
            -- 1001, 1002,
        },
        -- Plages de buckets exclues { min, max } (bornes incluses).
        -- Ex. si le script de logement met chaque shell dans un bucket >= 1000 : { 1000, 999999 }
        bucketRanges = {
            -- { 1000, 999999 },
        },
        -- Zones exclues. Une zone correspond si TOUTES les conditions indiquées sont vraies :
        --   minZ / maxZ       : altitude (shells dans le ciel ou sous la map)
        --   min / max         : boîte { x =, y =, z = } (coins opposés)
        --   center / radius   : sphère { x =, y =, z = } + rayon en mètres
        --   bucket            : limite la zone à un routing bucket précis
        -- Attention : une zone d'altitude seule (minZ) s'applique aussi aux véhicules volants.
        -- Choisir une altitude au-dessus des vols normaux, ou l'associer à un bucket.
        zones = {
            -- { name = 'shells_ciel',     minZ = 1000.0 },
            -- { name = 'shells_sous_sol', maxZ = -150.0 },
            -- { name = 'garage_agence',   min = { x = -820.0, y = 170.0, z = 60.0 }, max = { x = -790.0, y = 200.0, z = 80.0 } },
            -- { name = 'showroom',        center = { x = -45.0, y = -1098.0, z = 26.0 }, radius = 25.0, bucket = 0 },
        },
    },

    Policies = {
        destroyed  = 'impound',
        water      = 'impound',
        waterLevel = 0.75, -- niveau d'immersion (0–1) à partir duquel le véhicule est « dans l'eau »
        delay      = 30,   -- s avant d'appliquer la politique (laisse le temps de réparer / sortir de l'eau)
        impoundPrice = 500,

        -- Abandon : sans interaction (conducteur) depuis N jours → action. 0 = désactivé.
        abandonDays          = 7,
        abandonAction        = 'impound',
        abandonStaff         = false, -- appliquer aussi aux véhicules staff
        abandonCheckInterval = 3600,  -- s entre deux vérifications

        -- Entité supprimée par une autre ressource (/dv, nettoyage) alors que le véhicule
        -- est toujours « sorti » : 'respawn' (réapparaît) ou 'drop' (perd la persistance)
        externalDelete = 'respawn',
        -- Délai (s) avant de lire l'état garage après la disparition d'une entité :
        -- laisse le temps à qbx_garages/la fourrière d'écrire en base.
        externalCheckDelay = 3,
    },

    ---------------------------------------------------------------------------
    -- Anti-doublon : suivi des plaques des véhicules NON persistants en jeu
    ---------------------------------------------------------------------------
    AntiDupe = {
        -- Types de population GTA ignorés (trafic PNJ) : leurs plaques ne sont pas suivies.
        -- 1 aléatoire permanent, 2 garé, 3 patrouille, 4 scénario, 5 ambiant.
        -- Les véhicules créés par des scripts (garages, concessions : type 7) restent suivis.
        -- Mettre {} pour tout suivre (comportement d'origine).
        ignorePopulationTypes = { 1, 2, 3, 4, 5 },
    },

    Cache = {
        heavyMax = 512, -- nb max de jeux de props/déformation gardés en RAM (LRU)
    },

    ---------------------------------------------------------------------------
    -- Sécurité
    ---------------------------------------------------------------------------
    Security = {
        maxReportDistance = 60.0, -- distance max joueur ↔ véhicule pour accepter un rapport
        candidateCooldown = 60,   -- (s) cache négatif des plaques non possédées
        maxPropsSize      = 16384, -- taille max du JSON de props (octets) ; au-delà : rejet + log
        -- Clés de props inconnues (nouvelles versions d'ox_lib) : conservées si ce
        -- sont des scalaires simples (nombre borné, booléen, chaîne courte), sinon ignorées.
        keepUnknownProps  = true,
        -- Déplacement max d'un véhicule entre deux ticks du streamer avant log « téléporté »
        teleportDistance  = 250.0,

        -- Rate limiting (seau à jetons par joueur et par point d'entrée) :
        -- rate = jetons rechargés par seconde, burst = réserve max.
        rateLimits = {
            snapshot  = { rate = 1.0,  burst = 8 },   -- snapshots spontanés (sortie, moteur, dégâts)
            applied   = { rate = 20.0, burst = 100 }, -- acquittements (bornés par les envois serveur)
            candidate = { rate = 0.5,  burst = 3 },   -- candidats à l'auto-persistance
            player    = { rate = 1.0,  burst = 3 },   -- menu « Mes véhicules »
            admin     = { rate = 5.0,  burst = 20 },  -- panneau staff
        },

        -- Avertissements de sécurité : au-delà de N en 5 minutes, alerte (log + webhook)
        strikesBeforeAlert = 10,
    },

    ---------------------------------------------------------------------------
    -- Permissions et commandes
    ---------------------------------------------------------------------------
    Permissions = {
        -- Groupe ACE autorisé à utiliser les commandes staff.
        -- La ressource ajoute l'ACE « qbx_persistence.staff » à ce groupe.
        group = 'group.admin',
    },

    Commands = {
        -- joueurs
        myVehicles = 'mesvehicules',
        myVehiclesKey = '',      -- touche par défaut (ex. 'F7'), '' = aucune ; modifiable par le joueur
        -- staff
        persist   = 'persist',
        unpersist = 'unpersist',
        spawn     = 'pspawn',    -- dialogue de spawn (modèle, persistant, verrouillé, gelé, invincible)
        admin     = 'padmin',    -- panneau : véhicules du chunk, TP, suppression, fourrière, gel
        debug     = 'pdebug',    -- overlay : chunks + véhicules persistés et leur état
        profile   = 'pprofile',  -- statistiques de performance
        loadtest  = 'ploadtest', -- /ploadtest <n> | /ploadtest clear
    },

    Admin = {
        listMax = 200,          -- véhicules max listés dans le panneau
        debugRadius = 250.0,    -- rayon des données envoyées à l'overlay
        debugInterval = 2000,   -- rafraîchissement de l'overlay
        debugDrawDistance = 120.0,
    },

    ---------------------------------------------------------------------------
    -- Test de charge (staff) : génère N véhicules persistants autour du joueur
    ---------------------------------------------------------------------------
    LoadTest = {
        models  = { 'blista', 'asea', 'premier', 'sultan', 'futo', 'panto', 'issi2', 'prairie' },
        spacing = 7.0,  -- écart entre deux véhicules de la grille
        max     = 1000, -- garde-fou
    },

    ---------------------------------------------------------------------------
    -- Logs
    ---------------------------------------------------------------------------
    Logs = {
        -- Webhook Discord : dans server.cfg, `set qbx_persistence_webhook "https://..."`
        -- (utiliser `set`, PAS `setr`, pour qu'il ne soit pas envoyé aux clients).
        webhookConvar = 'qbx_persistence_webhook',
        console = true, -- recopier les logs staff/sécurité dans la console serveur
    },
}
