-- Migration 001 : tables de qbx_persistence (MariaDB 10.6+)
-- Idempotente (IF NOT EXISTS) : peut être relancée sans risque.
-- Appliquée automatiquement au démarrage (Database.autoInstall = true), une seule fois
-- (table persist_schema). Ne pas modifier une migration déjà livrée : en ajouter une nouvelle.
-- (Ne pas mettre de point-virgule dans les commentaires : le fichier est découpé sur ce caractère.)

-- Métadonnées légères : seule table lue intégralement au démarrage
CREATE TABLE IF NOT EXISTS `persist_vehicles` (
  `id`               INT UNSIGNED      NOT NULL AUTO_INCREMENT,
  `vehicle_id`       INT               NULL DEFAULT NULL,
  `citizenid`        VARCHAR(50)       NULL DEFAULT NULL,
  `plate`            VARCHAR(8)        NOT NULL,
  `model`            VARCHAR(64)       NOT NULL,
  `model_hash`       INT               NOT NULL,
  `vtype`            VARCHAR(16)       NOT NULL DEFAULT 'automobile',
  `x`                FLOAT             NOT NULL,
  `y`                FLOAT             NOT NULL,
  `z`                FLOAT             NOT NULL,
  `heading`          FLOAT             NOT NULL,
  `chunk_x`          SMALLINT          NOT NULL,
  `chunk_y`          SMALLINT          NOT NULL,
  `bucket`           INT UNSIGNED      NOT NULL DEFAULT 0,
  `flags`            SMALLINT UNSIGNED NOT NULL DEFAULT 0,
  `props_hash`       INT               NOT NULL DEFAULT 0,
  `last_interaction` INT UNSIGNED      NOT NULL DEFAULT 0,
  `created_at`       TIMESTAMP         NOT NULL DEFAULT CURRENT_TIMESTAMP,
  `updated_at`       TIMESTAMP         NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  PRIMARY KEY (`id`),
  UNIQUE KEY `uq_plate` (`plate`),
  UNIQUE KEY `uq_vehicle_id` (`vehicle_id`),
  KEY `idx_chunk` (`chunk_x`, `chunk_y`),
  KEY `idx_citizenid` (`citizenid`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Données lourdes (props JSON canonique) : lues uniquement au spawn
CREATE TABLE IF NOT EXISTS `persist_vehicle_props` (
  `id`    INT UNSIGNED NOT NULL,
  `props` MEDIUMTEXT   NOT NULL,
  PRIMARY KEY (`id`),
  CONSTRAINT `fk_pvp_id` FOREIGN KEY (`id`) REFERENCES `persist_vehicles` (`id`) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Déformation : une ligne seulement si le véhicule est déformé
CREATE TABLE IF NOT EXISTS `persist_vehicle_deformation` (
  `id`      INT UNSIGNED     NOT NULL,
  `version` TINYINT UNSIGNED NOT NULL,
  `data`    TEXT             NOT NULL,
  PRIMARY KEY (`id`),
  CONSTRAINT `fk_pvd_id` FOREIGN KEY (`id`) REFERENCES `persist_vehicles` (`id`) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
