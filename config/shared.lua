--[[
    bluff-persist — configuration PARTAGÉE (serveur + client)
    ============================================================
    Ce fichier est envoyé aux clients : uniquement ce dont le client a besoin,
    aucun seuil de sécurité ni secret. Le reste est dans config/server.lua.

    Toutes les distances sont en mètres, les durées en millisecondes.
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
        notify    = 'bluff_ui',        -- bluff_ui (bandeau Bluff RP, repli ox_lib) | ox_lib
    },

    ---------------------------------------------------------------------------
    -- Découpage spatial
    ---------------------------------------------------------------------------
    Chunks = {
        -- Taille d'un chunk (carré). Doit être >= Streaming.despawnRadius pour
        -- que seuls les 8 chunks voisins soient examinés.
        size = 350.0,
        -- Grille fine (m) à l'intérieur d'un chunk, pour l'évaluation des joueurs en
        -- mouvement : seules les cellules qui touchent le cercle de spawn sont parcourues.
        cellSize = 50.0,
    },

    Streaming = {
        collisionTimeout   = 8000,  -- (client) attente du chargement de la collision du sol
    },

    Save = {
        -- Rendre persistant automatiquement un véhicule possédé (player_vehicles,
        -- état « sorti ») quand son conducteur en descend.
        autoPersistOwned  = true,
        restoreEngineState = true,  -- rallumer le moteur au respawn s'il tournait
        -- Déclencheurs côté client
        engineCheckInterval = 1000, -- vérif « moteur coupé », UNIQUEMENT en conduisant un véhicule persistant
        damageDebounce      = 2500, -- regroupe les dégâts successifs en un seul snapshot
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
        maxPasses = 30,         -- nombre max de chocs (un point à la fois)
        passDelay = 50,         -- ms entre deux chocs
        tolerance = 0.8,        -- un point est atteint à 80 % de sa cible
        -- Force par mètre manquant (× 1 / fDeformationDamageMult). Mesuré en jeu : ≈ 0,004 m par unité
        -- de force sur la Sultan (mult 0,7) → 175 pour viser juste ; 140 vise un peu court (complété au choc suivant).
        damageMultiplier = 140.0,
        -- Mesuré en jeu (/pdiagdeform, Sultan) : seul « point × 2 » + grand rayon enfonce la carrosserie
        -- (× 1 ou × 2 avec rayon 0.6 : 0 m). Le rayon de SetVehicleDamage n'est pas une distance en mètres.
        positionScale = 2.0,    -- choc donné au point mesuré × N (hors de la carrosserie)
        radius = 1000.0,        -- rayon de SetVehicleDamage
        maxChars = 4096,        -- taille max acceptée par le serveur
    },

    Admin = {
        debugDrawDistance = 120.0,
    },

    Commands = {
        myVehicles = 'mesvehicules',
        myVehiclesKey = '',      -- touche par défaut (ex. 'F7'), '' = aucune ; modifiable par le joueur
    },
}
