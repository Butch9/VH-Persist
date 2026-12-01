-- OPTIONNEL : clé étrangère vers player_vehicles (qbx_vehicles).
-- Effet : si un véhicule joueur est supprimé de player_vehicles (vente, suppression admin…),
-- sa persistance est supprimée automatiquement par MariaDB.
-- Pré-requis À VÉRIFIER : player_vehicles.id doit être de type INT (signé) et la table en InnoDB.
-- Sans ce script, la ressource fait la même réconciliation au démarrage et à chaque spawn.

ALTER TABLE `persist_vehicles`
  ADD CONSTRAINT `fk_pv_vehicle_id`
  FOREIGN KEY (`vehicle_id`) REFERENCES `player_vehicles` (`id`) ON DELETE CASCADE;
