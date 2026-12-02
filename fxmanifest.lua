fx_version 'cerulean'
game 'gta5'
lua54 'yes'
use_experimental_fxv2_oal 'yes'

name 'qbx_persistence'
description 'Persistance des véhicules (joueurs + staff) avec streaming par chunks'
version '2.2.2'

-- ox_lib fournit `lib`, `cache` et un `require` qui charge les modules de la ressource.
shared_scripts {
    '@ox_lib/init.lua',
}

server_scripts {
    '@oxmysql/lib/MySQL.lua',
    'server/main.lua',
}

client_scripts {
    'client/main.lua',
}

-- Fichiers chargés côté client via `require` : ils doivent être listés ici.
-- (Les modules serveur n'ont pas besoin d'y figurer.)
files {
    'config/shared.lua', -- config/server.lua n'est PAS envoyé aux clients
    'shared/*.lua',
    'client/*.lua',
    'bridge/client.lua',
    'bridge/**/client.lua',
    'locales/*.json',
}

-- Refus net au démarrage si OneSync est désactivé ou l'artifact trop ancien
-- (CreateVehicleServerSetter, SetEntityOrphanMode, statebags). Même minimum que qbx_core.
dependencies {
    '/server:10731',
    '/onesync',
    'ox_lib',
    'oxmysql',
    'qbx_core',
}
