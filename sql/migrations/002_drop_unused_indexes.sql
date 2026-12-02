-- Migration 002 : retire deux index jamais utilisés par une requête
-- (la table est lue entièrement au démarrage, tout le reste se fait en mémoire).
-- idx_chunk coûtait une mise à jour d'index à chaque changement de chunk d'un véhicule.
-- (Pas de point-virgule dans les commentaires : le fichier est découpé sur ce caractère.)

ALTER TABLE `persist_vehicles` DROP INDEX IF EXISTS `idx_chunk`;

ALTER TABLE `persist_vehicles` DROP INDEX IF EXISTS `idx_citizenid`;
