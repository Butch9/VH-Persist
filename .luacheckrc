-- Configuration luacheck : Lua 5.4 + globales FiveM/CfxLua, ox_lib et oxmysql.
-- Chaque natif listé ici a été relu (existence + côté client/serveur).
-- Un nouveau natif non listé déclenche un avertissement W113 : le relire avant de l'ajouter.
std = 'lua54'
max_line_length = false
codes = true
ignore = {
    '212', -- argument inutilisé (handlers d'events)
}
exclude_files = { '.git/**' }

read_globals = {
    os = { fields = { 'nanotime' } },
    -- CfxLua / runtime
    'Citizen', 'CreateThread', 'Wait', 'SetTimeout', 'promise', 'json', 'exports', 'source',
    'AddEventHandler', 'RegisterNetEvent', 'TriggerClientEvent', 'TriggerLatentClientEvent', 'TriggerServerEvent', 'TriggerEvent',
    'AddStateBagChangeHandler', 'GetEntityFromStateBagName', 'Entity', 'GlobalState', 'Player',
    'GetCurrentResourceName', 'GetResourceState', 'LoadResourceFile', 'GetConvar', 'IsDuplicityVersion', 'GetGameTimer',
    'GetHashKey', 'PerformHttpRequest', 'RegisterCommand', 'vector3', 'vec3',
    -- ox_lib / oxmysql
    'lib', 'cache', 'MySQL',
    -- natifs serveur
    'GetPlayers', 'GetPlayerPed', 'GetPlayerName', 'GetPlayerRoutingBucket', 'IsPlayerAceAllowed', 'IsPrincipalAceAllowed',
    'CreateVehicleServerSetter', 'SetEntityOrphanMode', 'SetEntityRoutingBucket', 'GetEntityRoutingBucket',
    'GetAllVehicles', 'GetVehicleType', 'GetVehicleDoorLockStatus', 'GetVehicleEngineHealth',
    'GetVehicleBodyHealth', 'GetVehiclePetrolTankHealth', 'GetEntityVelocity', 'GetEntityHealth',
    'NetworkGetEntityOwner', 'NetworkGetFirstEntityOwner', 'NetworkGetEntityFromNetworkId', 'NetworkGetNetworkIdFromEntity',
    -- natifs communs
    'DoesEntityExist', 'DeleteEntity', 'FreezeEntityPosition', 'GetEntityCoords', 'GetEntityHeading',
    'GetEntityModel', 'GetEntityType', 'GetPedInVehicleSeat', 'GetVehiclePedIsIn',
    'GetVehicleNumberPlateText', 'SetVehicleNumberPlateText', 'SetVehicleDoorsLocked', 'SetEntityCoords',
    'SetEntityHeading',
    -- natifs client
    'NetToVeh', 'VehToNet', 'NetworkDoesNetworkIdExist', 'NetworkGetEntityIsNetworked',
    'HasCollisionLoadedAroundEntity', 'RequestCollisionAtCoord', 'GetIsVehicleEngineRunning',
    'SetVehicleEngineOn', 'SetVehicleFuelLevel', 'GetVehicleFuelLevel', 'SetEntityInvincible',
    'SetVehicleCanBeVisiblyDamaged', 'IsEntityDead', 'GetEntitySubmergedLevel',
    'GetModelDimensions', 'GetVehicleDeformationAtPos', 'SetVehicleDamage', 'GetVehicleHandlingFloat', 'IsEntityPositionFrozen', 'SetVehicleKeepEngineOnWhenAbandoned',
    'GetInvokingResource', 'GetEntityPopulationType', 'RegisterKeyMapping', 'SetNewWaypoint', 'GetDisplayNameFromVehicleModel', 'GetLabelText',
    'IsModelInCdimage', 'IsModelAVehicle', 'IsThisModelABoat', 'IsThisModelAJetski', 'IsThisModelAHeli',
    'IsThisModelAPlane', 'IsThisModelABike', 'IsThisModelABicycle', 'IsThisModelATrain',
    'SetTextFont', 'SetTextScale', 'SetTextColour', 'SetTextOutline', 'SetTextCentre', 'BeginTextCommandDisplayText',
    'AddTextComponentSubstringPlayerName', 'EndTextCommandDisplayText', 'World3dToScreen2d', 'DrawLine',
    'GetClosestVehicleNodeWithHeading', 'GetGroundZFor_3dCoord', 'GetWaterHeight', 'SetVehicleOnGroundProperly',
}

files['fxmanifest.lua'] = {
    read_globals = {
        'fx_version', 'game', 'lua54', 'use_experimental_fxv2_oal', 'name', 'description', 'version',
        'shared_scripts', 'server_scripts', 'client_scripts', 'files', 'dependencies',
    },
}

-- Outils de test : le runtime simulé définit volontairement des globales FiveM.
files['tools/**/*.lua'] = { ignore = { '1', '2', '3' } }
