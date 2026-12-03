--[[
    bluff-persist — configuration SERVEUR
    ========================================
    Ce fichier n'est PAS envoyé aux clients (absent de `files` dans fxmanifest.lua) :
    seuils de sécurité, exclusions, politiques et SQL restent invisibles pour un tricheur.
    Les réglages dont le client a besoin sont dans config/shared.lua (chargé ici aussi).

    Toutes les distances sont en mètres, les durées en millisecondes
    sauf mention contraire (« s » = secondes, « j » = jours).
]]
local config = require 'config.shared'

local server = {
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
        -- Garde-fou au démarrage : si plus de maxStalePurge véhicules joueurs ET plus de
        -- maxStaleRatio d'entre eux ne sont plus « sortis » d'après la table des garages
        -- (requête cassée, mauvaise colonne…), la purge est annulée et une alerte est journalisée.
        maxStalePurge = 10,
        maxStaleRatio = 0.5,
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
    -- Streaming par proximité
    ---------------------------------------------------------------------------
    Streaming = {
        tickInterval       = 1500,  -- lecture des positions joueurs (1000–2000 conseillé)
        -- Le travail d'un tick est découpé en tranches de N ms de CPU, réparties sur 95 % de
        -- l'intervalle : pas de pic visible dans resmon. 0.04 ≈ 0,004 ms affiché au repos (64 joueurs).
        sliceBudgetMs      = 0.04,
        spawnRadius        = 300.0, -- un véhicule apparaît si un joueur est plus près que ça
        despawnRadius      = 350.0, -- …et disparaît si plus aucun joueur n'est plus près que ça (hystérésis)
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
    },

    ---------------------------------------------------------------------------
    -- Sauvegarde
    ---------------------------------------------------------------------------
    Save = {
        snapshotTimeout   = 2500,  -- attente d'un snapshot demandé à un client

        -- Write-behind : les changements sont regroupés et écrits toutes les N secondes
        -- (+ flush complet à l'arrêt de la ressource et aux arrêts/restarts txAdmin).
        flushInterval = 30, -- s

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
        -- Arriéré : au-delà de backlogThreshold snapshots en file, débit relevé à fullIngestBacklog/s
        -- (évite que les sauvegardes prennent du retard quand beaucoup de joueurs sont actifs).
        backlogThreshold = 40,
        fullIngestBacklog = 6,
        -- Snapshots en file max par joueur : un joueur (ou un client modifié) ne peut pas
        -- occuper toute la file partagée. Au-delà, ses nouveaux snapshots sont refusés.
        maxQueuedPerPlayer = 10,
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
        -- 'keep' par défaut : l'état du véhicule est conservé tel quel (épave, véhicule coulé),
        -- sans envoi automatique en fourrière ni retour au garage (qui le ferait ressortir
        -- dans son état du dernier rangement, donc « réparé »).
        destroyed  = 'keep',
        water      = 'keep',
        waterLevel = 0.75, -- niveau d'immersion (0–1) à partir duquel le véhicule est « dans l'eau »
        -- L'immersion est mesurée par le client, donc falsifiable : le serveur la CONFIRME avec
        -- la position réelle du véhicule. Sans confirmation, la politique « eau » ne s'applique pas.
        waterMaxZ  = 0.0,  -- confirmé sous cette altitude (mer ≈ 0). À VÉRIFIER en jeu (véhicule coulé au port)
        -- Plans d'eau au-dessus du niveau de la mer (lacs, rivières, Alamo Sea…) : même format
        -- que Exclusions.zones. Le véhicule doit être DANS la zone (ex. maxZ = surface de l'eau).
        waterZones = {
            -- { name = 'alamo_sea', center = { x = 1300.0, y = 4200.0, z = 30.0 }, radius = 1000.0, maxZ = 29.5 },
        },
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
        -- Copie NON persistée de la plaque d'un véhicule persistant EN JEU : jamais légitime
        -- (qbx_garages refuse de sortir un véhicule déjà sur la map). Le véhicule persistant
        -- n'est jamais remplacé. 'delete' : copie supprimée ; 'log' : seulement signalée.
        duplicates = 'delete',
        -- Copie d'un véhicule « en données » (ex. sortie de fourrière) : la persistance ne lui est
        -- transférée que si le garage prouve l'avoir créée (statebag serveur `vehicleid` de
        -- qbx_garages). false = toute copie créée par le serveur est acceptée (moins sûr).
        requireGarageProof = true,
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
        -- La ressource ajoute l'ACE « bluff-persist.staff » à ce groupe.
        group = 'group.admin',
    },

    Commands = {
        -- staff
        persist   = 'persist',
        unpersist = 'unpersist',
        spawn     = 'pspawn',    -- dialogue de spawn (modèle, persistant, verrouillé, gelé, invincible)
        admin     = 'padmin',    -- panneau : véhicules du chunk, TP, suppression, fourrière, gel
        debug     = 'pdebug',    -- overlay : chunks + véhicules persistés et leur état
        profile   = 'pprofile',  -- statistiques de performance
        check     = 'pcheck',    -- autodiagnostic : cohérence de l'état en mémoire
        loadtest  = 'ploadtest', -- /ploadtest <n> | /ploadtest clear
    },

    Admin = {
        listMax = 200,          -- véhicules max listés dans le panneau
        debugRadius = 250.0,    -- rayon des données envoyées à l'overlay
        debugInterval = 2000,   -- rafraîchissement de l'overlay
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
        -- Webhook Discord : dans server.cfg, `set bluff_persist_webhook "https://..."`
        -- (utiliser `set`, PAS `setr`, pour qu'il ne soit pas envoyé aux clients).
        webhookConvar = 'bluff_persist_webhook',
        console = true, -- recopier les logs staff/sécurité dans la console serveur
    },
}

-- Fusion : les sections partagées (Save, Streaming, Admin, Commands…) sont complétées
-- par leurs réglages serveur ; un même module `config` pour tout le code serveur.
for section, values in pairs(server) do
    local target = config[section]
    if type(target) == 'table' then
        for k, v in pairs(values) do target[k] = v end
    else
        config[section] = values
    end
end

return config
