-- CS430 Team 7 - working schema v1.1 (MySQL 8.0.29 or later; tested on 8.0.46).
-- Design authority: SHARED_DATABASE_CONTRACT.md v1.1 (takes precedence) and
-- CS430_Project_Instructions.pdf, sections 11-16.
-- Team 7 imports ACRONYM only. Tables used only by Dex-Net 2.1 or BODex are kept for
-- contract completeness (contract section 1) and stay empty for Team 7.
-- Twenty logical tables plus object_variants, which separates per-file/scale
-- metadata from mesh identity and avoids repeating it for every candidate grasp.
-- Reference seeds follow contract section 4 for all three datasets. hand_joints is NOT
-- seeded: its joint limits come only from fusion_reference_ddl.sql, which is unavailable.
-- No source objects, source grasps, simulation results or ingest runs are fabricated.
-- This file creates tables, indexes, constraints and views; the ETL is a separate script.
-- Re-running this same version preserves data rows and re-applies the contract
-- reference values. It is not a migration: CREATE TABLE IF NOT EXISTS never alters an
-- existing table, so a database built from an older draft must be rebuilt.
-- Natural keys/checksums must also be compared by ETL before skipping an existing row.
--
-- Collation policy (v1.1): every table declares DEFAULT CHARSET=utf8mb4
-- COLLATE=utf8mb4_0900_bin, so no column depends on the database default. Codes,
-- identifiers, frames and units are declared ascii/ascii_bin (case-sensitive, as the
-- contract requires). The database default below therefore affects no column; it matches
-- the instructions' example (section 4.4) and the existing cs430_team7.

CREATE DATABASE IF NOT EXISTS cs430_team7
    CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
USE cs430_team7;
SET NAMES utf8mb4;
SET time_zone = '+00:00';

CREATE TABLE IF NOT EXISTS dataset_sources (
    dataset_code VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin PRIMARY KEY,
    source_version VARCHAR(100) NOT NULL,
    source_url TEXT NULL,
    license_note TEXT NULL,
    retrieval_snapshot VARCHAR(255) NULL,
    CONSTRAINT ck_dataset_code CHECK (dataset_code IN ('acronym','dexnet21','bodex'))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

CREATE TABLE IF NOT EXISTS grippers (
    gripper_id VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin PRIMARY KEY,
    dataset_code VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    gripper_type VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    source_evidence TEXT NOT NULL,
    UNIQUE KEY uq_gripper_dataset (dataset_code, gripper_id),
    FOREIGN KEY (dataset_code) REFERENCES dataset_sources(dataset_code),
    CONSTRAINT ck_gripper_type CHECK (gripper_type IN ('parallel_jaw','dexterous_hand')),
    CONSTRAINT ck_gripper_mapping CHECK (
        (dataset_code='acronym' AND gripper_id='franka_panda' AND gripper_type='parallel_jaw') OR
        (dataset_code='dexnet21' AND gripper_id='yumi_5cm' AND gripper_type='parallel_jaw') OR
        (dataset_code='bodex' AND gripper_id IN ('bodex_shadow_right','bodex_allegro_right','bodex_leap_right')
         AND gripper_type='dexterous_hand'))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

CREATE TABLE IF NOT EXISTS hand_models (
    gripper_id VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin PRIMARY KEY,
    n_joints SMALLINT UNSIGNED NOT NULL,
    config_width SMALLINT UNSIGNED NOT NULL,
    root_layout VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    translation_unit VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    angle_unit VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    quaternion_order VARCHAR(8) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    model_file VARCHAR(512) NULL,
    model_commit VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NULL,
    menagerie_commit VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NULL,
    synthesis_model_file VARCHAR(512) NULL,
    notes TEXT NULL,
    FOREIGN KEY (gripper_id) REFERENCES grippers(gripper_id),
    CONSTRAINT ck_hand_layout CHECK (config_width=7+n_joints AND
        root_layout='tx,ty,tz,qw,qx,qy,qz' AND translation_unit='m' AND
        angle_unit='rad' AND quaternion_order='wxyz'),
    CONSTRAINT ck_hand_joint_count CHECK (
        (gripper_id='bodex_shadow_right' AND n_joints=22) OR
        (gripper_id IN ('bodex_allegro_right','bodex_leap_right') AND n_joints=16))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

CREATE TABLE IF NOT EXISTS hand_joints (
    gripper_id VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    joint_index SMALLINT UNSIGNED NOT NULL,
    joint_name VARCHAR(100) NOT NULL,
    mjcf_lower_rad DOUBLE NOT NULL,
    mjcf_upper_rad DOUBLE NOT NULL,
    synthesis_joint_name VARCHAR(100) NULL,
    synthesis_lower_rad DOUBLE NULL,
    synthesis_upper_rad DOUBLE NULL,
    synthesis_alias_status VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NULL,
    PRIMARY KEY (gripper_id, joint_index),
    UNIQUE KEY uq_hand_joint_name (gripper_id, joint_name),
    FOREIGN KEY (gripper_id) REFERENCES hand_models(gripper_id),
    CONSTRAINT ck_joint_limits CHECK (mjcf_lower_rad<=mjcf_upper_rad),
    CONSTRAINT ck_synthesis_alias CHECK (synthesis_alias_status IS NULL OR
        synthesis_alias_status IN ('same_name','inferred')),
    CONSTRAINT ck_synthesis_limits CHECK (
        (synthesis_lower_rad IS NULL AND synthesis_upper_rad IS NULL) OR
        (synthesis_lower_rad IS NOT NULL AND synthesis_upper_rad IS NOT NULL AND
         synthesis_lower_rad<=synthesis_upper_rad))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

CREATE TABLE IF NOT EXISTS metric_definitions (
    metric_id SMALLINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    dataset_code VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    metric_name VARCHAR(100) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    source_field VARCHAR(255) NULL,
    meaning TEXT NOT NULL,
    -- The contract's Unit text, verbatim (section 4.2): 'none', 'not stated in source'
    -- or 'unknown'. NOT NULL so the three cases never collapse into an empty field.
    unit VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    preferred_direction VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    invalid_sentinel DOUBLE NULL,
    documented_threshold DOUBLE NULL,
    positives_only BOOLEAN NOT NULL DEFAULT FALSE,
    evaluation_method TEXT NOT NULL,
    parameters_json JSON NULL,
    UNIQUE KEY uq_metric_name (metric_name),
    UNIQUE KEY uq_metric_dataset (dataset_code, metric_id),
    UNIQUE KEY uq_metric_dataset_name (dataset_code, metric_name),
    FOREIGN KEY (dataset_code) REFERENCES dataset_sources(dataset_code),
    CONSTRAINT ck_metric_unit CHECK (unit IN ('none','not stated in source','unknown')),
    CONSTRAINT ck_metric_direction CHECK (preferred_direction IN ('higher','lower','binary','none')),
    CONSTRAINT ck_metric_positives CHECK (positives_only IN (0,1) AND
        ((metric_name='bodex_sim_pass_6dir' AND positives_only=1) OR
         (metric_name<>'bodex_sim_pass_6dir' AND positives_only=0)))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

-- Columns follow contract section 4.10 exactly. Each value is as the named source states
-- it; a parameter the source does not state is NULL (never a default).
CREATE TABLE IF NOT EXISTS simulation_protocols (
    protocol_id VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin PRIMARY KEY,
    dataset_code VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    metric_name VARCHAR(100) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    protocol_role VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    source_reference TEXT NOT NULL,
    simulator VARCHAR(64) NULL,
    object_mass_kg DOUBLE NULL,
    mass_status VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    gravity_mode VARCHAR(255) NULL,
    n_directions SMALLINT UNSIGNED NULL,
    hold_duration_s DOUBLE NULL,
    trans_threshold_m DOUBLE NULL,
    angle_threshold_deg DOUBLE NULL,
    friction_tangential DOUBLE NULL,
    friction_torsional DOUBLE NULL,
    max_initial_penetration_m DOUBLE NULL,
    timestep_s DOUBLE NULL,
    notes TEXT NULL,
    FOREIGN KEY (dataset_code, metric_name) REFERENCES metric_definitions(dataset_code, metric_name),
    CONSTRAINT ck_protocol_role CHECK (protocol_role IN ('paper','code_main','code_baseline')),
    CONSTRAINT ck_protocol_mass_status CHECK (mass_status IN ('confirmed','unconfirmed'))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

CREATE TABLE IF NOT EXISTS validity_checks (
    check_code VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin PRIMARY KEY,
    dataset_code VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NULL,
    check_origin VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    description TEXT NOT NULL,
    tolerance DOUBLE NULL,
    FOREIGN KEY (dataset_code) REFERENCES dataset_sources(dataset_code),
    CONSTRAINT ck_validity_origin CHECK (check_origin='load_time'),
    CONSTRAINT ck_validity_code CHECK (check_code IN (
        'load_pose_finite','load_rotation_orthonormal','load_planar_params_complete',
        'bodex_quat_unit_norm','bodex_squeeze_identity',
        'bodex_joints_within_mjcf_limits','bodex_scene_path_matches_file'))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

CREATE TABLE IF NOT EXISTS ingest_runs (
    ingest_run_id CHAR(36) CHARACTER SET ascii COLLATE ascii_bin PRIMARY KEY,
    script_name VARCHAR(255) NOT NULL,
    script_version VARCHAR(100) NOT NULL,
    started_at_utc DATETIME(6) NOT NULL,
    finished_at_utc DATETIME(6) NULL,
    mysql_version VARCHAR(100) NOT NULL,
    run_status VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT 'running',
    rows_parsed BIGINT UNSIGNED NOT NULL DEFAULT 0,
    rows_loaded BIGINT UNSIGNED NOT NULL DEFAULT 0,
    rows_rejected BIGINT UNSIGNED NOT NULL DEFAULT 0,
    rows_skipped BIGINT UNSIGNED NOT NULL DEFAULT 0,
    validation_summary TEXT NULL,
    CONSTRAINT ck_run_uuid CHECK (REGEXP_LIKE(ingest_run_id,
        '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$','c')),
    CONSTRAINT ck_run_status CHECK (run_status IN ('running','completed','failed')),
    CONSTRAINT ck_run_finish CHECK (
        (run_status='running' AND finished_at_utc IS NULL) OR
        (run_status IN ('completed','failed') AND finished_at_utc IS NOT NULL AND
         finished_at_utc>=started_at_utc))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

CREATE TABLE IF NOT EXISTS objects (
    object_id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    dataset_code VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    source_object_id VARCHAR(128) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    source_category VARCHAR(255) NULL,
    mesh_relpath VARCHAR(512) COLLATE utf8mb4_0900_bin NULL,
    object_frame VARCHAR(64) NULL,
    ingest_run_id CHAR(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    UNIQUE KEY uq_object_source (dataset_code, source_object_id),
    UNIQUE KEY uq_object_dataset (dataset_code, object_id),
    FOREIGN KEY (dataset_code) REFERENCES dataset_sources(dataset_code),
    FOREIGN KEY (ingest_run_id) REFERENCES ingest_runs(ingest_run_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

-- Relative paths are rooted at the project directory, e.g. data/grasps/file.h5.
-- For a mesh not downloaded, original_location holds the source mesh reference,
-- storage_relpath and sha256 are NULL, and access_status states its availability.
CREATE TABLE IF NOT EXISTS asset_files (
    asset_id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    dataset_code VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    object_id BIGINT UNSIGNED NULL,
    asset_kind VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    original_location TEXT NOT NULL,
    source_asset_ref VARCHAR(512) COLLATE utf8mb4_0900_bin NOT NULL,
    storage_relpath VARCHAR(512) COLLATE utf8mb4_0900_bin NULL,
    sha256 CHAR(64) CHARACTER SET ascii COLLATE ascii_bin NULL,
    size_bytes BIGINT UNSIGNED NULL,
    access_status VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    ingest_run_id CHAR(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    UNIQUE KEY uq_asset_reference (dataset_code, source_asset_ref),
    UNIQUE KEY uq_asset_dataset (dataset_code, asset_id),
    FOREIGN KEY (dataset_code) REFERENCES dataset_sources(dataset_code),
    FOREIGN KEY (dataset_code, object_id) REFERENCES objects(dataset_code, object_id),
    FOREIGN KEY (ingest_run_id) REFERENCES ingest_runs(ingest_run_id),
    CONSTRAINT ck_asset_kind CHECK (asset_kind IN ('archive','hdf5','npz','npy','mesh','sdf',
        'urdf','mjcf','rgb','depth','pointcloud','camera_metadata','config','readme')),
    CONSTRAINT ck_asset_access CHECK (access_status IN ('available','not_downloaded','missing','restricted')),
    CONSTRAINT ck_asset_hash CHECK (sha256 IS NULL OR REGEXP_LIKE(sha256,'^[0-9a-f]{64}$','c')),
    CONSTRAINT ck_asset_available CHECK (access_status<>'available' OR
        (storage_relpath IS NOT NULL AND sha256 IS NOT NULL AND size_bytes IS NOT NULL))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

-- One immutable checksum snapshot per source asset read during a particular run.
CREATE TABLE IF NOT EXISTS ingest_run_files (
    ingest_run_id CHAR(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    asset_id BIGINT UNSIGNED NOT NULL,
    source_file_relpath VARCHAR(512) COLLATE utf8mb4_0900_bin NOT NULL,
    source_file_sha256 CHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    source_file_bytes BIGINT UNSIGNED NOT NULL,
    PRIMARY KEY (ingest_run_id, asset_id),
    UNIQUE KEY uq_run_file_path (ingest_run_id, source_file_relpath),
    FOREIGN KEY (ingest_run_id) REFERENCES ingest_runs(ingest_run_id),
    FOREIGN KEY (asset_id) REFERENCES asset_files(asset_id),
    CONSTRAINT ck_run_file_hash CHECK (REGEXP_LIKE(source_file_sha256,'^[0-9a-f]{64}$','c'))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

-- ACRONYM source_variant_id is the exact HDF5 basename without .h5.
-- Scale and physical values belong in object_physical_properties per variant.
-- An object's multiple scales share one objects row and one split assignment.
CREATE TABLE IF NOT EXISTS object_variants (
    variant_id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    dataset_code VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    object_id BIGINT UNSIGNED NOT NULL,
    source_variant_id VARCHAR(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    source_asset_id BIGINT UNSIGNED NOT NULL,
    gripper_id VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    source_gripper_configuration JSON NULL,
    expected_grasps BIGINT UNSIGNED NULL,
    ingest_run_id CHAR(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    UNIQUE KEY uq_variant_source (object_id, source_variant_id),
    UNIQUE KEY uq_variant_dataset (dataset_code, variant_id),
    UNIQUE KEY uq_variant_asset (variant_id, source_asset_id),
    FOREIGN KEY (dataset_code, object_id) REFERENCES objects(dataset_code, object_id),
    FOREIGN KEY (dataset_code, source_asset_id) REFERENCES asset_files(dataset_code, asset_id),
    FOREIGN KEY (dataset_code, gripper_id) REFERENCES grippers(dataset_code, gripper_id),
    FOREIGN KEY (ingest_run_id) REFERENCES ingest_runs(ingest_run_id),
    FOREIGN KEY (ingest_run_id, source_asset_id) REFERENCES ingest_run_files(ingest_run_id, asset_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

CREATE TABLE IF NOT EXISTS split_assignments (
    object_id BIGINT UNSIGNED PRIMARY KEY,
    dataset_code VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    split VARCHAR(8) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    split_origin VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    source_official_split VARCHAR(8) CHARACTER SET ascii COLLATE ascii_bin NULL,
    ingest_run_id CHAR(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    FOREIGN KEY (dataset_code, object_id) REFERENCES objects(dataset_code, object_id),
    FOREIGN KEY (ingest_run_id) REFERENCES ingest_runs(ingest_run_id),
    CONSTRAINT ck_split_value CHECK (split IN ('train','val','test')),
    CONSTRAINT ck_split_origin CHECK (split_origin='primary_object_split_v1'),
    CONSTRAINT ck_official_split CHECK (
        (dataset_code='bodex' AND source_official_split IS NOT NULL AND source_official_split IN ('train','test')) OR
        (dataset_code<>'bodex' AND source_official_split IS NULL))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

CREATE TABLE IF NOT EXISTS object_physical_properties (
    variant_id BIGINT UNSIGNED NOT NULL,
    property_name VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    value_numeric DOUBLE NULL,
    value_json JSON NULL,
    unit VARCHAR(64) NULL,
    unit_status VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    value_state VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    source_field VARCHAR(255) NULL,
    source_asset_id BIGINT UNSIGNED NOT NULL,
    ingest_run_id CHAR(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    PRIMARY KEY (variant_id, property_name),
    FOREIGN KEY (variant_id, source_asset_id) REFERENCES object_variants(variant_id, source_asset_id),
    FOREIGN KEY (ingest_run_id) REFERENCES ingest_runs(ingest_run_id),
    FOREIGN KEY (ingest_run_id, source_asset_id) REFERENCES ingest_run_files(ingest_run_id, asset_id),
    CONSTRAINT ck_property_name CHECK (property_name IN
        ('mass','density','friction','scale','volume','center_of_mass','inertia')),
    CONSTRAINT ck_property_unit CHECK (
        (unit_status='source_documented' AND unit IS NOT NULL) OR
        (unit_status='not_stated_in_source' AND unit IS NULL)),
    CONSTRAINT ck_property_state CHECK (value_state IN
        ('present','not_provided_by_source','set_by_protocol','unavailable','unknown')),
    CONSTRAINT ck_property_value CHECK (
        (value_state='present' AND source_field IS NOT NULL AND
            (value_numeric IS NOT NULL OR value_json IS NOT NULL)) OR
        (value_state<>'present' AND value_numeric IS NULL AND value_json IS NULL)),
    CONSTRAINT ck_property_protocol CHECK (value_state<>'set_by_protocol' OR source_field IS NULL)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

CREATE TABLE IF NOT EXISTS scenes (
    scene_id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    dataset_code VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    source_scene_id VARCHAR(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    scene_kind VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    ingest_run_id CHAR(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    UNIQUE KEY uq_scene_source (dataset_code, source_scene_id),
    UNIQUE KEY uq_scene_dataset (dataset_code, scene_id),
    FOREIGN KEY (dataset_code) REFERENCES dataset_sources(dataset_code),
    FOREIGN KEY (ingest_run_id) REFERENCES ingest_runs(ingest_run_id),
    CONSTRAINT ck_scene_kind CHECK (dataset_code='dexnet21' AND scene_kind='dexnet21_pile')
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

CREATE TABLE IF NOT EXISTS scene_objects (
    scene_id BIGINT UNSIGNED NOT NULL,
    object_id BIGINT UNSIGNED NOT NULL,
    dataset_code VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    membership_basis VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    ingest_run_id CHAR(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    PRIMARY KEY (scene_id, object_id),
    FOREIGN KEY (dataset_code, scene_id) REFERENCES scenes(dataset_code, scene_id),
    FOREIGN KEY (dataset_code, object_id) REFERENCES objects(dataset_code, object_id),
    FOREIGN KEY (ingest_run_id) REFERENCES ingest_runs(ingest_run_id),
    CONSTRAINT ck_scene_membership CHECK (dataset_code='dexnet21' AND membership_basis='grasped_in_datapoint')
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

CREATE TABLE IF NOT EXISTS observations (
    observation_id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    dataset_code VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    source_observation_ref VARCHAR(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    scene_id BIGINT UNSIGNED NOT NULL,
    subset_name VARCHAR(100) NOT NULL,
    tensor_file_number CHAR(5) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    tensor_row_index INT UNSIGNED NOT NULL,
    traj_id BIGINT NULL,
    depth_asset_id BIGINT UNSIGNED NOT NULL,
    camera VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    ingest_run_id CHAR(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    UNIQUE KEY uq_observation_ref (dataset_code, source_observation_ref),
    UNIQUE KEY uq_observation_position (subset_name, tensor_file_number, tensor_row_index),
    UNIQUE KEY uq_observation_dataset (dataset_code, observation_id),
    FOREIGN KEY (dataset_code, scene_id) REFERENCES scenes(dataset_code, scene_id),
    FOREIGN KEY (dataset_code, depth_asset_id) REFERENCES asset_files(dataset_code, asset_id),
    FOREIGN KEY (ingest_run_id) REFERENCES ingest_runs(ingest_run_id),
    CONSTRAINT ck_observation_camera CHECK (dataset_code='dexnet21' AND camera='dexnet21_rendered'),
    CONSTRAINT ck_tensor_number CHECK (REGEXP_LIKE(tensor_file_number,'^[0-9]{5}$','c'))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

CREATE TABLE IF NOT EXISTS grasps (
    grasp_id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    dataset_code VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    variant_id BIGINT UNSIGNED NOT NULL,
    source_grasp_id VARCHAR(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    acronym_source_key VARCHAR(255) CHARACTER SET ascii COLLATE ascii_bin
        GENERATED ALWAYS AS (CASE WHEN dataset_code='acronym' THEN source_grasp_id ELSE NULL END) VIRTUAL,
    source_row_index INT UNSIGNED NOT NULL,
    pose_representation VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    pose_matrix_json JSON NULL,
    planar_parameters_json JSON NULL,
    pose_from_frame VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT 'unknown',
    pose_to_frame VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT 'unknown',
    translation_unit VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT 'unknown',
    observation_id BIGINT UNSIGNED NULL,
    ingest_run_id CHAR(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    UNIQUE KEY uq_grasp_variant_row (variant_id, source_row_index),
    UNIQUE KEY uq_acronym_grasp_source (acronym_source_key),
    UNIQUE KEY uq_grasp_dataset (dataset_code, grasp_id),
    FOREIGN KEY (dataset_code, variant_id) REFERENCES object_variants(dataset_code, variant_id),
    FOREIGN KEY (dataset_code, observation_id) REFERENCES observations(dataset_code, observation_id),
    FOREIGN KEY (ingest_run_id) REFERENCES ingest_runs(ingest_run_id),
    CONSTRAINT ck_grasp_representation CHECK (
        (dataset_code='acronym' AND pose_representation='6dof_se3' AND
         pose_matrix_json IS NOT NULL AND planar_parameters_json IS NULL AND observation_id IS NULL) OR
        (dataset_code='dexnet21' AND pose_representation='planar_image' AND
         pose_matrix_json IS NULL AND planar_parameters_json IS NOT NULL AND observation_id IS NOT NULL) OR
        (dataset_code='bodex' AND pose_representation='floating_hand_qpos' AND
         pose_matrix_json IS NULL AND planar_parameters_json IS NULL AND observation_id IS NULL AND
         pose_from_frame='hand_root' AND pose_to_frame='object' AND translation_unit='m')),
    CONSTRAINT ck_pose_matrix_shape CHECK (pose_matrix_json IS NULL OR (
        JSON_TYPE(pose_matrix_json)='ARRAY' AND JSON_LENGTH(pose_matrix_json)=4 AND
        JSON_TYPE(JSON_EXTRACT(pose_matrix_json,'$[0]'))='ARRAY' AND JSON_LENGTH(pose_matrix_json,'$[0]')=4 AND
        JSON_TYPE(JSON_EXTRACT(pose_matrix_json,'$[1]'))='ARRAY' AND JSON_LENGTH(pose_matrix_json,'$[1]')=4 AND
        JSON_TYPE(JSON_EXTRACT(pose_matrix_json,'$[2]'))='ARRAY' AND JSON_LENGTH(pose_matrix_json,'$[2]')=4 AND
        JSON_TYPE(JSON_EXTRACT(pose_matrix_json,'$[3]'))='ARRAY' AND JSON_LENGTH(pose_matrix_json,'$[3]')=4)),
    CONSTRAINT ck_planar_shape CHECK (planar_parameters_json IS NULL OR
        (JSON_TYPE(planar_parameters_json)='ARRAY' AND JSON_LENGTH(planar_parameters_json)=6))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

CREATE TABLE IF NOT EXISTS grasp_configurations (
    grasp_id BIGINT UNSIGNED NOT NULL,
    dataset_code VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    stage VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    gripper_id VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    root_tx DOUBLE NOT NULL,
    root_ty DOUBLE NOT NULL,
    root_tz DOUBLE NOT NULL,
    root_qw DOUBLE NOT NULL,
    root_qx DOUBLE NOT NULL,
    root_qy DOUBLE NOT NULL,
    root_qz DOUBLE NOT NULL,
    joint_values_json JSON NOT NULL,
    source_asset_id BIGINT UNSIGNED NOT NULL,
    ingest_run_id CHAR(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    PRIMARY KEY (grasp_id, stage),
    FOREIGN KEY (dataset_code, grasp_id) REFERENCES grasps(dataset_code, grasp_id),
    FOREIGN KEY (gripper_id) REFERENCES hand_models(gripper_id),
    FOREIGN KEY (ingest_run_id) REFERENCES ingest_runs(ingest_run_id),
    FOREIGN KEY (ingest_run_id, source_asset_id) REFERENCES ingest_run_files(ingest_run_id, asset_id),
    CONSTRAINT ck_configuration_stage CHECK (dataset_code='bodex' AND stage IN ('pregrasp','grasp','squeeze')),
    CONSTRAINT ck_configuration_width CHECK (JSON_TYPE(joint_values_json)='ARRAY' AND
        ((gripper_id='bodex_shadow_right' AND JSON_LENGTH(joint_values_json)=22) OR
         (gripper_id IN ('bodex_allegro_right','bodex_leap_right') AND JSON_LENGTH(joint_values_json)=16)))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

CREATE TABLE IF NOT EXISTS grasp_metrics (
    grasp_id BIGINT UNSIGNED NOT NULL,
    metric_id SMALLINT UNSIGNED NOT NULL,
    dataset_code VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    value_numeric DOUBLE NULL,
    value_state VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    ingest_run_id CHAR(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    PRIMARY KEY (grasp_id, metric_id),
    KEY ix_metric_value (metric_id, value_state, value_numeric),
    FOREIGN KEY (dataset_code, grasp_id) REFERENCES grasps(dataset_code, grasp_id),
    FOREIGN KEY (dataset_code, metric_id) REFERENCES metric_definitions(dataset_code, metric_id),
    FOREIGN KEY (ingest_run_id) REFERENCES ingest_runs(ingest_run_id),
    CONSTRAINT ck_metric_value_state CHECK (value_state IN
        ('present','invalid_sentinel','not_applicable','unknown','unavailable')),
    CONSTRAINT ck_metric_value_state_null CHECK (
        (value_state IN ('present','invalid_sentinel') AND value_numeric IS NOT NULL) OR
        (value_state IN ('not_applicable','unknown','unavailable') AND value_numeric IS NULL)),
    CONSTRAINT ck_bodex_positive CHECK (dataset_code<>'bodex' OR
        (value_state='present' AND value_numeric IS NOT NULL AND value_numeric=1))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

-- scene_id stays nullable (NULL = not scene-specific, contract section 2.3). A primary key
-- column cannot be NULL, so the key uses scene_key, a STORED generated copy of scene_id
-- with NULL mapped to 0. scenes.scene_id is AUTO_INCREMENT from 1, so 0 never collides.
-- Tested on MySQL 8.0.46, also with sql_require_primary_key=ON.
CREATE TABLE IF NOT EXISTS grasp_validity_flags (
    grasp_id BIGINT UNSIGNED NOT NULL,
    check_code VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    scene_id BIGINT UNSIGNED NULL,
    scene_key BIGINT UNSIGNED GENERATED ALWAYS AS (IFNULL(scene_id,0)) STORED NOT NULL,
    source_value TEXT NULL,
    passed BOOLEAN NOT NULL,
    ingest_run_id CHAR(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    PRIMARY KEY (grasp_id, check_code, scene_key),
    KEY ix_check_outcome (check_code, passed),
    FOREIGN KEY (grasp_id) REFERENCES grasps(grasp_id),
    FOREIGN KEY (check_code) REFERENCES validity_checks(check_code),
    FOREIGN KEY (scene_id) REFERENCES scenes(scene_id),
    FOREIGN KEY (ingest_run_id) REFERENCES ingest_runs(ingest_run_id),
    CONSTRAINT ck_validity_boolean CHECK (passed IN (0,1)),
    CONSTRAINT ck_current_checks_source CHECK (source_value IS NULL AND scene_id IS NULL)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin;

-- Reference seeds: contract section 4 ("Load the reference tables exactly as listed").
-- Licence notes: CS430_Project_Instructions.pdf section 22 (p.39).
-- ACRONYM retrieval_snapshot: archive size/SHA-256 verified by Team 7 against the
-- allocation release README on 2026-11-30; download date = local file timestamp.
-- Dex-Net 2.1 and BODex archives were not retrieved by Team 7; their snapshot fields
-- quote the contract's version identifiers only.
-- Upserts re-apply the contract values on every run (reference rows are fixed by the
-- contract); data rows reference metric_id, which an update never changes.
-- hand_joints is intentionally NOT seeded (limits only in fusion_reference_ddl.sql).
START TRANSACTION;
INSERT INTO dataset_sources (dataset_code,source_version,source_url,license_note,retrieval_snapshot)
VALUES
('acronym','acronym.tar.gz','https://github.com/NVlabs/acronym',
 'Dataset: CC BY-NC 4.0; source code: MIT. The code''s MIT licence is not permission to redistribute ShapeNet meshes; original geometry (ShapeNetSem) has separate access and rights obligations. Do not redistribute dataset files; cite the dataset. (Instructions section 22)',
 'acronym.tar.gz 1713052866 bytes, SHA-256 984764bbf352119d9d2a91f1ed5c06a022346536b302d8a4fa61685662a7380c (matches release README; verified 2026-11-30); local download timestamp 2026-11-07'),
('dexnet21','dexnet_2.1.zip','https://berkeleyautomation.github.io/dex-net/',
 'The Dex-Net 2.1 README contains no licence statement; terms unconfirmed (licence unknown). Do not redistribute the data. Cite Mahler and Goldberg, CoRL 2017. (Instructions section 22)',
 'Not retrieved by Team 7. Contract reference: dexnet_2.1.zip 678345647 bytes, SHA-256 a5cc862eb53af3084d5683cc99ab6aaf7d4c68a04969364aa8699229e417b25b'),
('bodex','bodex_hf_7f25e59b','https://huggingface.co/datasets/JiayiChenPKU/BODex',
 'The dataset card states CC BY-NC 4.0 (non-commercial, attribution). Terms of the upstream object meshes (ShapeNet, YCB, KIT, BigBIRD, Google Scanned Objects) have not been checked; unconfirmed. Do not redistribute. Cite Chen, Ke and Wang, ICRA 2025. (Instructions section 22)',
 'Not retrieved by Team 7. Contract reference: Hugging Face revision 7f25e59b111ef3405aea242199ec3e07f2965c13; archive sizes and SHA-256 in contract section 4.1')
AS n ON DUPLICATE KEY UPDATE source_version=n.source_version, source_url=n.source_url,
    license_note=n.license_note, retrieval_snapshot=n.retrieval_snapshot;

INSERT INTO grippers (gripper_id,dataset_code,gripper_type,source_evidence)
VALUES
('franka_panda','acronym','parallel_jaw',
 'HDF5 gripper/type = panda; gripper/configuration holds the source value (unit not stated)'),
('yumi_5cm','dexnet21','parallel_jaw',
 'README: 5 cm width, custom ABB YuMi grippers; config.yaml: gripper: yumi_metal_spline'),
('bodex_shadow_right','bodex','dexterous_hand',
 'Shadow right hand, MJCF assets/hand/shadow/right_hand.xml of DexGraspBench d9ea6cf (MuJoCo Menagerie shadow_hand, 9da3f77); 22 joints'),
('bodex_allegro_right','bodex','dexterous_hand',
 'Allegro right hand, MJCF assets/hand/allegro/right_hand.xml of DexGraspBench d9ea6cf (Menagerie wonik_allegro); 16 joints'),
('bodex_leap_right','bodex','dexterous_hand',
 'LEAP right hand, MJCF assets/hand/leap/right_hand.xml of DexGraspBench d9ea6cf (includes Menagerie leap_hand/right_hand.xml, 9da3f77); 16 joints')
AS n ON DUPLICATE KEY UPDATE dataset_code=n.dataset_code, gripper_type=n.gripper_type,
    source_evidence=n.source_evidence;

INSERT INTO hand_models (gripper_id,n_joints,config_width,root_layout,translation_unit,angle_unit,
    quaternion_order,model_file,model_commit,menagerie_commit,synthesis_model_file,notes)
VALUES
('bodex_shadow_right',22,29,'tx,ty,tz,qw,qx,qy,qz','m','rad','wxyz',
 'assets/hand/shadow/right_hand.xml','d9ea6cf282de1f463c20fa54b4f68d7025bad40e','9da3f77',
 'src/curobo/content/assets/robot/shadow_hand/right_sim.urdf',
 'model_file is in DexGraspBench; synthesis_model_file is in BODex at commit 06b9a3c90870d33bde9d6c665d4ed2819471407e. In the MJCF model, joints J2 and J1 of each finger are coupled by a tendon.'),
('bodex_allegro_right',16,23,'tx,ty,tz,qw,qx,qy,qz','m','rad','wxyz',
 'assets/hand/allegro/right_hand.xml','d9ea6cf282de1f463c20fa54b4f68d7025bad40e',NULL,
 'src/curobo/content/assets/robot/allegro_description/allegro_hand_description_right.urdf',
 'model_file is in DexGraspBench; synthesis_model_file is in BODex at commit 06b9a3c90870d33bde9d6c665d4ed2819471407e. MJCF based on MuJoCo Menagerie wonik_allegro (Menagerie commit not stated in the contract). URDF aliases are inferred from the model tree and limits.'),
('bodex_leap_right',16,23,'tx,ty,tz,qw,qx,qy,qz','m','rad','wxyz',
 'assets/hand/leap/right_hand.xml','d9ea6cf282de1f463c20fa54b4f68d7025bad40e','9da3f77',
 'src/curobo/content/assets/robot/leap_description/urdf/leap_hand_simplified.urdf',
 'model_file is in DexGraspBench and includes Menagerie leap_hand/right_hand.xml; synthesis_model_file is in BODex at commit 06b9a3c90870d33bde9d6c665d4ed2819471407e. The synthesis URDF and the MJCF model disagree on the limits of th_axl and th_mcp; checks use the MJCF limits. URDF aliases are inferred from the model tree and limits.')
AS n ON DUPLICATE KEY UPDATE n_joints=n.n_joints, config_width=n.config_width,
    root_layout=n.root_layout, translation_unit=n.translation_unit, angle_unit=n.angle_unit,
    quaternion_order=n.quaternion_order, model_file=n.model_file, model_commit=n.model_commit,
    menagerie_commit=n.menagerie_commit, synthesis_model_file=n.synthesis_model_file, notes=n.notes;

INSERT INTO metric_definitions
    (dataset_code,metric_name,source_field,meaning,unit,preferred_direction,
     invalid_sentinel,documented_threshold,positives_only,evaluation_method,parameters_json)
VALUES
('acronym','acronym_object_in_gripper','grasps/qualities/flex/object_in_gripper',
 'Simulated (FleX) outcome: 1 = object still in the gripper, 0 = not. A simulated outcome, not measured physical success or force closure.',
 'none','binary',NULL,NULL,0,'NVIDIA FleX simulation (ACRONYM)',NULL),
('acronym','acronym_object_motion_during_closing_linear','grasps/qualities/flex/object_motion_during_closing_linear',
 'Simulated object motion while closing (as named in the source)',
 'not stated in source','none',NULL,NULL,0,'NVIDIA FleX simulation (ACRONYM)',NULL),
('acronym','acronym_object_motion_during_closing_angular','grasps/qualities/flex/object_motion_during_closing_angular',
 'As above, angular: simulated angular object motion while closing (as named in the source)',
 'not stated in source','none',NULL,NULL,0,'NVIDIA FleX simulation (ACRONYM)',NULL),
('acronym','acronym_object_motion_during_shaking_linear','grasps/qualities/flex/object_motion_during_shaking_linear',
 'Simulated object motion while shaking (as named in the source)',
 'not stated in source','none',NULL,NULL,0,'NVIDIA FleX simulation (ACRONYM)',NULL),
('acronym','acronym_object_motion_during_shaking_angular','grasps/qualities/flex/object_motion_during_shaking_angular',
 'As above, angular: simulated angular object motion while shaking (as named in the source)',
 'not stated in source','none',NULL,NULL,0,'NVIDIA FleX simulation (ACRONYM)',NULL),
('dexnet21','dexnet21_supervisor_label','labels',
 '1 = the grasp was planned by the Dex-Net 2.0 algorithmic supervisor, 0 = random antipodal grasp. Not a success label.',
 'none','binary',NULL,NULL,0,'Dex-Net 2.0 algorithmic supervisor (Dex-Net 2.1 labels field)',NULL),
('dexnet21','dexnet21_robust_epsilon','grasp_metrics',
 'Robust epsilon metric from the Dex-Net 2.0 graphical model (config.yaml: robust_ferrari_canny, friction_coef: 0.5)',
 'not stated in source','higher',NULL,0.002,0,'Dex-Net 2.0 graphical model, config.yaml metric robust_ferrari_canny',
 JSON_OBJECT('config_metric','robust_ferrari_canny','friction_coef',0.5,'sigma_friction_coef',0.1,
             'threshold_note','README: threshold to generate 0-1 labels; metadata only')),
('dexnet21','dexnet21_grasp_collision_metrics','grasp_collision_metrics',
 'Undocumented in the source README; store the raw value only',
 'unknown','none',NULL,NULL,0,'Undocumented in the source README',NULL),
('bodex','bodex_sim_pass_6dir',
 'presence of the grasp in succ_collect/<code>/floating/<variant>.npy (the files contain no metric field)',
 '1 = the grasp is in the released BODex success set. In the authors'' MuJoCo test it held the object within 5 cm and 15 degrees under a force or gravity applied in each of six directions (object mass unconfirmed). Positives only: failed grasps were not released, so every stored value is 1.',
 'none','binary',NULL,NULL,1,'Authors'' MuJoCo simulation test; producing protocol unconfirmed (see simulation_protocols)',NULL)
AS n ON DUPLICATE KEY UPDATE dataset_code=n.dataset_code, source_field=n.source_field,
    meaning=n.meaning, unit=n.unit, preferred_direction=n.preferred_direction,
    invalid_sentinel=n.invalid_sentinel, documented_threshold=n.documented_threshold,
    positives_only=n.positives_only, evaluation_method=n.evaluation_method,
    parameters_json=n.parameters_json;

INSERT INTO simulation_protocols (protocol_id,dataset_code,metric_name,protocol_role,source_reference,
    simulator,object_mass_kg,mass_status,gravity_mode,n_directions,hold_duration_s,trans_threshold_m,
    angle_threshold_deg,friction_tangential,friction_torsional,max_initial_penetration_m,timestep_s,notes)
VALUES
('bodex_fc_paper','bodex','bodex_sim_pass_6dir','paper',
 'BODex paper, arXiv 2412.16490 (v1-v3), Section V','MuJoCo',0.03,'unconfirmed',
 'gravity 9.8 m/s^2 applied in each of 6 directions',6,3.0,0.05,15,0.6,0.02,NULL,NULL,
 'Hold stated as "more than 3 s" (stored as 3.0, contract 4.10). Initial penetration and timestep not stated.'),
('dexgraspbench_fc_main_d9ea6cf','bodex','bodex_sim_pass_6dir','code_main',
 'DexGraspBench main @ d9ea6cf, config/task/eval.yaml','MuJoCo',0.1,'unconfirmed',
 'gravity disabled; external force 10 m/s^2 x mass in each of 6 directions',6,2.0,0.05,15,0.6,0.02,0.01,NULL,
 'Hold 2.0 s per direction. Timestep not stated in the contract.'),
('dexgraspbench_fc_baseline_9c961a4','bodex','bodex_sim_pass_6dir','code_baseline',
 'DexGraspBench baseline @ 9c961a4, config/task/eval.yaml','MuJoCo',0.03,'unconfirmed',
 'gravity disabled; external force 10 m/s^2 x mass in each of 6 directions',6,2.0,0.05,15,0.6,0.02,0.01,NULL,
 'Gravity/force and thresholds are "as main" in contract 4.10. Hold 2.0 s per direction. Timestep not stated.')
AS n ON DUPLICATE KEY UPDATE dataset_code=n.dataset_code, metric_name=n.metric_name,
    protocol_role=n.protocol_role, source_reference=n.source_reference, simulator=n.simulator,
    object_mass_kg=n.object_mass_kg, mass_status=n.mass_status, gravity_mode=n.gravity_mode,
    n_directions=n.n_directions, hold_duration_s=n.hold_duration_s,
    trans_threshold_m=n.trans_threshold_m, angle_threshold_deg=n.angle_threshold_deg,
    friction_tangential=n.friction_tangential, friction_torsional=n.friction_torsional,
    max_initial_penetration_m=n.max_initial_penetration_m, timestep_s=n.timestep_s, notes=n.notes;

INSERT INTO validity_checks (check_code,dataset_code,check_origin,description,tolerance)
VALUES
('load_pose_finite',NULL,'load_time',
 'All datasets. passed = FALSE when any pose number (for BODex: any number of any of the three stages) is NaN or infinite.',NULL),
('load_rotation_orthonormal','acronym','load_time',
 'passed = FALSE when the 3x3 rotation R has max abs(R^T R - I) > 1e-4 or abs(det(R) - 1) > 1e-4 (double precision).',0.0001),
('load_planar_params_complete','dexnet21','load_time',
 'passed = FALSE when any of the six hand_poses values is missing.',NULL),
('bodex_quat_unit_norm','bodex','load_time',
 'passed = FALSE when, for any stage, abs(sqrt(qw^2 + qx^2 + qy^2 + qz^2) - 1) > 1e-4.',0.0001),
('bodex_squeeze_identity','bodex','load_time',
 'passed = FALSE when the squeeze root differs from the grasp root in any of its 7 numbers, or any squeeze joint differs from 2 x grasp - pregrasp of the same joint by more than 1e-6 rad (computed in DOUBLE).',0.000001),
('bodex_joints_within_mjcf_limits','bodex','load_time',
 'passed = FALSE when any pre-grasp or grasp joint value lies outside [mjcf_lower_rad - 1e-6, mjcf_upper_rad + 1e-6] of its hand_joints row. Squeeze values are not checked.',0.000001),
('bodex_scene_path_matches_file','bodex','load_time',
 'passed = FALSE when the file''s scene_path is not assets/object/DGN_2k/scene_cfg/<code>/floating/<variant>.npy for the file''s own object code and scale variant.',NULL)
AS n ON DUPLICATE KEY UPDATE dataset_code=n.dataset_code, check_origin=n.check_origin,
    description=n.description, tolerance=n.tolerance;
COMMIT;

-- Stable joins use natural identities in their output. All large-data values
-- remain DOUBLE/JSON numbers without rounding. ETL preserves nonfinite source
-- poses in their HDF5 asset, puts NULL at nonfinite JSON entries, and records
-- load_pose_finite=FALSE; original source values remain reconstructible.
CREATE OR REPLACE VIEW v_grasp_details AS
SELECT g.grasp_id,g.dataset_code,ds.source_version,o.object_id,o.source_object_id,
       o.source_category,o.mesh_relpath,v.variant_id,v.source_variant_id,v.gripper_id,
       gr.gripper_type,v.source_gripper_configuration,g.source_grasp_id,g.source_row_index,
       g.pose_representation,g.pose_matrix_json,g.planar_parameters_json,
       g.pose_from_frame,g.pose_to_frame,g.translation_unit,g.observation_id,
       a.storage_relpath AS source_file_relpath,a.sha256 AS source_file_sha256,
       sp.split,sp.split_origin,sp.source_official_split,g.ingest_run_id
FROM grasps g
JOIN object_variants v ON v.variant_id=g.variant_id
JOIN objects o ON o.object_id=v.object_id
JOIN dataset_sources ds ON ds.dataset_code=g.dataset_code
JOIN grippers gr ON gr.gripper_id=v.gripper_id
JOIN asset_files a ON a.asset_id=v.source_asset_id
LEFT JOIN split_assignments sp ON sp.object_id=o.object_id;

CREATE OR REPLACE VIEW v_grasp_metric_details AS
SELECT d.*,md.metric_name,md.source_field AS metric_source_field,md.meaning AS metric_meaning,
       gm.value_numeric AS metric_value,md.unit AS metric_unit,
       md.preferred_direction AS metric_direction,md.positives_only,
       gm.value_state AS metric_value_state,gm.ingest_run_id AS metric_ingest_run_id
FROM v_grasp_details d
JOIN grasp_metrics gm ON gm.grasp_id=d.grasp_id
JOIN metric_definitions md ON md.metric_id=gm.metric_id;

-- Six export projections follow the column lists/order of contract section 7.
-- A Python CSV writer will serialize NULL as empty, Boolean as true/false,
-- UTC timestamps as ISO 8601, and DOUBLE values without rounding.
-- Lineage (v1.1): export rows take the source file path/SHA-256 from asset_files through a
-- NOT NULL foreign key, so no export row can disappear because a per-run
-- ingest_run_files row is missing. Missing run-level lineage is reported instead by
-- v_lineage_gaps, which must return zero rows before exporting.
CREATE OR REPLACE VIEW v_export_manifest AS
SELECT d.dataset_code AS source_name,d.source_version,d.source_object_id,d.source_grasp_id,
       d.gripper_id,d.mesh_relpath,
       CASE WHEN d.pose_representation='floating_hand_qpos' THEN 'grasp_configurations_export.csv'
            WHEN d.pose_representation='planar_image' THEN CAST(d.planar_parameters_json AS CHAR)
            ELSE CAST(d.pose_matrix_json AS CHAR) END AS grasp_pose_relpath_or_json,
       d.pose_representation,d.pose_from_frame,d.pose_to_frame,d.translation_unit,
       md.metric_name,gm.value_numeric AS metric_value,md.unit AS metric_unit,
       md.preferred_direction AS metric_direction,
       (gm.value_state='invalid_sentinel') AS metric_invalid_flag,
       gm.value_state AS metric_value_state,d.source_file_relpath,d.source_file_sha256,
       sc.source_scene_id,ob.source_observation_ref,d.split,d.split_origin,d.source_official_split,
       gm.ingest_run_id
FROM v_grasp_details d
JOIN grasp_metrics gm ON gm.grasp_id=d.grasp_id
JOIN metric_definitions md ON md.metric_id=gm.metric_id
LEFT JOIN observations ob ON ob.observation_id=d.observation_id
LEFT JOIN scenes sc ON sc.scene_id=ob.scene_id;

CREATE OR REPLACE VIEW v_object_properties_export AS
SELECT o.dataset_code AS source_name,ds.source_version,o.source_object_id,v.source_variant_id,
       p.property_name,p.value_numeric AS value,p.value_json,p.unit,p.unit_status,p.value_state,
       p.source_field,a.storage_relpath AS source_file_relpath,a.sha256 AS source_file_sha256,
       p.ingest_run_id
FROM object_physical_properties p
JOIN object_variants v ON v.variant_id=p.variant_id
JOIN objects o ON o.object_id=v.object_id
JOIN dataset_sources ds ON ds.dataset_code=o.dataset_code
JOIN asset_files a ON a.asset_id=p.source_asset_id;

CREATE OR REPLACE VIEW v_scene_links_export AS
SELECT o.dataset_code AS source_name,ds.source_version,s.source_scene_id,s.scene_kind,
       CAST(NULL AS CHAR) AS source_official_split,o.source_object_id,
       CAST(NULL AS CHAR) AS source_object_index,so.membership_basis,so.ingest_run_id
FROM scene_objects so
JOIN scenes s ON s.scene_id=so.scene_id
JOIN objects o ON o.object_id=so.object_id
JOIN dataset_sources ds ON ds.dataset_code=o.dataset_code;

CREATE OR REPLACE VIEW v_grasp_validity_export AS
SELECT d.dataset_code AS source_name,d.source_version,d.source_object_id,d.source_grasp_id,
       f.check_code,c.check_origin,s.source_scene_id,f.source_value,f.passed,f.ingest_run_id
FROM grasp_validity_flags f
JOIN v_grasp_details d ON d.grasp_id=f.grasp_id
JOIN validity_checks c ON c.check_code=f.check_code
LEFT JOIN scenes s ON s.scene_id=f.scene_id;

CREATE OR REPLACE VIEW v_ingest_runs_export AS
SELECT r.ingest_run_id,r.script_name,r.script_version,r.started_at_utc,r.finished_at_utc,
       r.mysql_version,f.source_file_relpath,f.source_file_sha256,f.source_file_bytes,
       r.rows_parsed,r.rows_loaded,r.rows_rejected,r.validation_summary
FROM ingest_runs r LEFT JOIN ingest_run_files f ON f.ingest_run_id=r.ingest_run_id;
-- LEFT JOIN: a run that recorded no files still appears (with empty file columns).

CREATE OR REPLACE VIEW v_grasp_configurations_export AS
SELECT d.dataset_code AS source_name,d.source_version,d.source_object_id,d.source_grasp_id,
       c.gripper_id,c.stage,c.root_tx,c.root_ty,c.root_tz,c.root_qw,c.root_qx,c.root_qy,c.root_qz,
       c.joint_values_json,a.storage_relpath AS source_file_relpath,c.ingest_run_id
FROM grasp_configurations c
JOIN v_grasp_details d ON d.grasp_id=c.grasp_id
JOIN asset_files a ON a.asset_id=c.source_asset_id;

-- Rows whose loading run did not record the source file it read (contract section 3), or
-- whose exported source file has no path or checksum. Expected result: zero rows.
-- object_variants, object_physical_properties and grasp_configurations already enforce the
-- (ingest_run_id, source asset) pair with a foreign key to ingest_run_files.
CREATE OR REPLACE VIEW v_lineage_gaps AS
SELECT 'grasps' AS table_name, g.grasp_id AS row_id, g.source_grasp_id AS source_key,
       g.ingest_run_id, 'run did not record its source file' AS problem
FROM grasps g
JOIN object_variants v ON v.variant_id=g.variant_id
LEFT JOIN ingest_run_files f ON f.ingest_run_id=g.ingest_run_id AND f.asset_id=v.source_asset_id
WHERE f.asset_id IS NULL
UNION ALL
SELECT 'grasp_metrics', gm.grasp_id, CONCAT(g.source_grasp_id,'|',md.metric_name),
       gm.ingest_run_id, 'run did not record its source file'
FROM grasp_metrics gm
JOIN grasps g ON g.grasp_id=gm.grasp_id
JOIN metric_definitions md ON md.metric_id=gm.metric_id
JOIN object_variants v ON v.variant_id=g.variant_id
LEFT JOIN ingest_run_files f ON f.ingest_run_id=gm.ingest_run_id AND f.asset_id=v.source_asset_id
WHERE f.asset_id IS NULL
UNION ALL
SELECT 'grasp_validity_flags', gf.grasp_id, CONCAT(g.source_grasp_id,'|',gf.check_code),
       gf.ingest_run_id, 'run did not record its source file'
FROM grasp_validity_flags gf
JOIN grasps g ON g.grasp_id=gf.grasp_id
JOIN object_variants v ON v.variant_id=g.variant_id
LEFT JOIN ingest_run_files f ON f.ingest_run_id=gf.ingest_run_id AND f.asset_id=v.source_asset_id
WHERE f.asset_id IS NULL
UNION ALL
SELECT 'object_variants', v.variant_id, v.source_variant_id, v.ingest_run_id,
       'source file has no storage path or SHA-256'
FROM object_variants v
JOIN asset_files a ON a.asset_id=v.source_asset_id
WHERE a.storage_relpath IS NULL OR a.sha256 IS NULL;

SELECT COUNT(*) AS base_tables FROM information_schema.tables
WHERE table_schema=DATABASE() AND table_type='BASE TABLE';
SELECT dataset_code, COUNT(*) AS metrics FROM metric_definitions GROUP BY dataset_code ORDER BY 1;
SELECT (SELECT COUNT(*) FROM dataset_sources) AS datasets, (SELECT COUNT(*) FROM grippers) AS grippers,
       (SELECT COUNT(*) FROM hand_models) AS hand_models, (SELECT COUNT(*) FROM hand_joints) AS hand_joints,
       (SELECT COUNT(*) FROM simulation_protocols) AS protocols,
       (SELECT COUNT(*) FROM validity_checks) AS validity_checks;
SELECT COUNT(*) AS objects_loaded FROM objects;
SELECT COUNT(*) AS grasps_loaded FROM grasps;
