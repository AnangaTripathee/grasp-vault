
USE cs430_team7;
SET @object_id_original = '160684937ae737ec5057ad0f363d6ddd';
SET @metric_name = 'acronym_object_in_gripper';

-- A. Count distinct object and grasp identities per dataset, without a metric join.
-- Tables: dataset_sources, objects, grasps. Shape: dataset_code, objects, grasps.
-- Expected: acronym=3946/8830000; seeded bodex and dexnet21=0/0.
-- Separate aggregates prevent object-by-grasp multiplication. Each PK is unique,
-- so COUNT(*) here is exactly the count of distinct identities in its base table.
SELECT ds.dataset_code, COALESCE(o.objects,0) AS objects,
       COALESCE(g.grasps,0) AS grasps
FROM dataset_sources ds
LEFT JOIN (SELECT dataset_code,COUNT(*) AS objects FROM objects GROUP BY dataset_code) o
  ON o.dataset_code=ds.dataset_code
LEFT JOIN (SELECT dataset_code,COUNT(*) AS grasps FROM grasps GROUP BY dataset_code) g
  ON g.dataset_code=ds.dataset_code
ORDER BY ds.dataset_code;

-- B. Stable dataset -> object -> variant -> gripper -> grasp join.
-- Tables: v_grasp_details and its six source tables. Shape: six identifying columns.
-- Expected: up to ten candidates for the known pilot object, all franka_panda/acronym.
SELECT dataset_code,source_version,source_object_id,source_variant_id,gripper_id,source_grasp_id
FROM v_grasp_details
WHERE dataset_code='acronym' AND source_object_id=@object_id_original
ORDER BY source_variant_id,source_row_index LIMIT 10;

-- C. Retrieve candidate poses for one ORIGINAL object ID, with mesh/source references.
-- Tables: v_grasp_details. Shape: object, mesh, grasp, pose/frame/unit/source/split.
-- Expected for pilot: 2000 candidates exist; this preview shows only the first ten.
-- Unknown coordinate semantics stay 'unknown'; a mesh path does not mean downloaded.
SELECT source_object_id,mesh_relpath,source_grasp_id,pose_matrix_json,
       pose_from_frame,pose_to_frame,translation_unit,source_file_relpath,split
FROM v_grasp_details
WHERE dataset_code='acronym' AND source_object_id=@object_id_original
ORDER BY source_variant_id,source_row_index LIMIT 10;

-- D. Aggregate within ONE named metric. Never average different metrics together.
-- Tables: metric_definitions, grasp_metrics. Shape: metric, unit, direction, n,min,max,mean.
-- Expected for default metric: n=8830000, min=0,max=1. Mean is a simulated
-- object-in-gripper fraction, NOT measured physical success.
SELECT md.metric_name,md.unit,md.preferred_direction,COUNT(*) AS n_values,
       MIN(gm.value_numeric) AS min_value,MAX(gm.value_numeric) AS max_value,
       AVG(gm.value_numeric) AS mean_value
FROM metric_definitions md JOIN grasp_metrics gm ON gm.metric_id=md.metric_id
WHERE md.dataset_code='acronym' AND md.metric_name=@metric_name AND gm.value_state='present'
GROUP BY md.metric_id,md.metric_name,md.unit,md.preferred_direction;

-- E1. Missing/unknown coordinate information; groups count GRASPS, not metric rows.
-- Tables: grasps. Expected: unknown frames/translation unit are documented, not errors.
SELECT dataset_code,pose_from_frame,pose_to_frame,translation_unit,COUNT(*) AS grasps
FROM grasps
WHERE pose_from_frame IS NULL OR pose_from_frame IN ('','unknown')
   OR pose_to_frame IS NULL OR pose_to_frame IN ('','unknown')
   OR translation_unit IS NULL OR translation_unit IN ('','unknown')
GROUP BY dataset_code,pose_from_frame,pose_to_frame,translation_unit;

-- E2. Missing values/unstated units, explicitly including set_by_protocol rows.
-- Tables: properties -> variants -> objects. Shape: property,state,unit status,n.
-- Expected: seven property groups of 4415 with not_stated_in_source; no invented SI units.
SELECT o.dataset_code,p.property_name,p.value_state,p.unit_status,COUNT(*) AS property_rows
FROM object_physical_properties p JOIN object_variants v ON v.variant_id=p.variant_id
JOIN objects o ON o.object_id=v.object_id
WHERE p.value_state<>'present' OR (p.value_numeric IS NULL AND p.value_json IS NULL)
   OR p.unit IS NULL OR p.unit_status='not_stated_in_source' OR p.value_state='set_by_protocol'
GROUP BY o.dataset_code,p.property_name,p.value_state,p.unit_status
ORDER BY o.dataset_code,p.property_name;

-- F1. Duplicate natural object keys. Expected: no rows.
SELECT dataset_code,source_object_id,COUNT(*) AS duplicates FROM objects
GROUP BY dataset_code,source_object_id HAVING COUNT(*)>1 LIMIT 20;
-- F2. Duplicate ACRONYM natural grasp identities. Expected: no rows.
SELECT acronym_source_key AS source_grasp_id,
       COUNT(*) AS duplicates
FROM grasps FORCE INDEX (uq_acronym_grasp_source)
WHERE acronym_source_key IS NOT NULL
GROUP BY acronym_source_key
HAVING COUNT(*) > 1
LIMIT 20;
-- F3. Missing valid run references across ALL 13 provenance-bearing data tables.
-- DISTINCT run IDs can use the run FK indexes, avoiding per-row run lookups.
-- A failed historical run is a valid provenance record, not an orphan.
WITH referenced_runs AS (
 SELECT ingest_run_id FROM objects GROUP BY ingest_run_id
 UNION SELECT ingest_run_id FROM asset_files GROUP BY ingest_run_id
 UNION SELECT ingest_run_id FROM ingest_run_files GROUP BY ingest_run_id
 UNION SELECT ingest_run_id FROM object_variants GROUP BY ingest_run_id
 UNION SELECT ingest_run_id FROM split_assignments GROUP BY ingest_run_id
 UNION SELECT ingest_run_id FROM object_physical_properties GROUP BY ingest_run_id
 UNION SELECT ingest_run_id FROM scenes GROUP BY ingest_run_id
 UNION SELECT ingest_run_id FROM scene_objects GROUP BY ingest_run_id
 UNION SELECT ingest_run_id FROM observations GROUP BY ingest_run_id
 UNION SELECT ingest_run_id FROM grasps GROUP BY ingest_run_id
 UNION SELECT ingest_run_id FROM grasp_configurations GROUP BY ingest_run_id
 UNION SELECT ingest_run_id FROM grasp_metrics GROUP BY ingest_run_id
 UNION SELECT ingest_run_id FROM grasp_validity_flags GROUP BY ingest_run_id
)
SELECT rr.ingest_run_id FROM referenced_runs rr
LEFT JOIN ingest_runs r ON r.ingest_run_id=rr.ingest_run_id
WHERE r.ingest_run_id IS NULL LIMIT 20;
-- F4. BODex grasps without exactly pregrasp/grasp/squeeze. Expected: no rows for Team 7.
SELECT g.source_grasp_id,COUNT(c.stage) AS n_stages
FROM grasps g LEFT JOIN grasp_configurations c ON c.grasp_id=g.grasp_id
WHERE g.dataset_code='bodex'
GROUP BY g.grasp_id,g.source_grasp_id
HAVING COUNT(c.stage)<>3 OR SUM(c.stage='pregrasp')<>1
 OR SUM(c.stage='grasp')<>1 OR SUM(c.stage='squeeze')<>1 LIMIT 20;

-- G. Validity outcomes, never joined to metric rows or used to rewrite measurements.
-- Tables: flags, definitions. Shape: check, origin, passed, n_grasps.
-- Expected: two groups, passed=1 and 8830000 each; failures remain visible if present.
SELECT f.check_code,c.check_origin,f.passed,COUNT(*) AS grasp_check_rows
FROM grasp_validity_flags f JOIN validity_checks c ON c.check_code=f.check_code
GROUP BY f.check_code,c.check_origin,f.passed ORDER BY f.check_code,f.passed;

-- H. Six export projections, reconstructible references, metric documentation, lineage.
-- PREVIEWS ONLY: LIMIT prevents sending 44.15M manifest rows to the terminal.
-- H is fully fulfilled only after etl/export_research.py has WRITTEN all six CSVs
-- and its actual counts/headers have passed verification. See SQL_README.md.
-- Header-only scene/configuration files are required even though their tables are empty.
SELECT * FROM v_export_manifest LIMIT 3;
SELECT * FROM v_object_properties_export LIMIT 3;
SELECT * FROM v_scene_links_export LIMIT 3;
SELECT * FROM v_grasp_validity_export LIMIT 3;
SELECT * FROM v_ingest_runs_export LIMIT 3;
SELECT * FROM v_grasp_configurations_export LIMIT 3;
-- Original metric-field names and meanings, not inferred from abbreviated labels.
SELECT dataset_code,metric_name,source_field,meaning,unit,evaluation_method
FROM metric_definitions WHERE dataset_code='acronym' ORDER BY metric_name;

-- Eight additional substantive Team 7 queries (separate from A-H).
-- Q01. Split distribution at OBJECT level. Tables: objects,split_assignments.
-- Shape: split,n_objects. Expected train=3181,val=387,test=378.
SELECT sp.split,COUNT(*) AS n_objects FROM objects o
JOIN split_assignments sp ON sp.object_id=o.object_id WHERE o.dataset_code='acronym'
GROUP BY sp.split ORDER BY sp.split;

-- Q02. Scale-file distribution at VARIANT level. Never label this as object count.
-- Tables: variants, splits. Expected train=3565,val=430,test=420.
SELECT sp.split,COUNT(*) AS n_variants FROM object_variants v
JOIN split_assignments sp ON sp.object_id=v.object_id WHERE v.dataset_code='acronym'
GROUP BY sp.split ORDER BY sp.split;

-- Q03. How many scale variants does each object have? Two-stage aggregation.
-- Expected: 3477 objects with one variant; 469 with two.
WITH object_counts AS (
 SELECT o.object_id,COUNT(v.variant_id) AS n_variants FROM objects o
 LEFT JOIN object_variants v ON v.object_id=o.object_id WHERE o.dataset_code='acronym'
 GROUP BY o.object_id
)
SELECT n_variants,COUNT(*) AS n_objects FROM object_counts GROUP BY n_variants ORDER BY n_variants;

-- Q04. Largest categories by object count; variant counts shown separately.
-- Tables: objects,variants. Shape: category,distinct_objects,variant_files; up to ten rows.
SELECT o.source_category,COUNT(DISTINCT o.object_id) AS distinct_objects,
       COUNT(v.variant_id) AS variant_files FROM objects o
LEFT JOIN object_variants v ON v.object_id=o.object_id WHERE o.dataset_code='acronym'
GROUP BY o.source_category ORDER BY distinct_objects DESC,o.source_category LIMIT 10;

-- Q05. Negative mass/volume examples: retain raw anomalies, do not repair/reject them.
-- Tables: properties,variants,objects. Expected four rows: two files x two properties.
SELECT o.source_object_id,v.source_variant_id,p.property_name,p.value_numeric,p.source_field
FROM object_physical_properties p JOIN object_variants v ON v.variant_id=p.variant_id
JOIN objects o ON o.object_id=v.object_id
WHERE o.dataset_code='acronym' AND p.property_name IN ('mass','volume') AND p.value_numeric<0
ORDER BY v.source_variant_id,p.property_name LIMIT 20;

-- Q06. Asset availability. A reference to a mesh is not a local downloaded mesh.
-- Tables: assets. Expected 4415 available HDF5,3946 not_downloaded meshes,1 available archive.
SELECT asset_kind,access_status,COUNT(*) AS assets,SUM(size_bytes) AS known_bytes
FROM asset_files WHERE dataset_code='acronym'
GROUP BY asset_kind,access_status ORDER BY asset_kind,access_status;

-- Q07. Import history and recovery: failed interrupted runs remain visible.
-- Tables: runs. Shape: run,status,grasp counts,duration seconds. Counts are GRASPS.
-- Expected: completed full run plus pilot/rerun/interrupted history; exact run count varies.
SELECT ingest_run_id,run_status,rows_parsed,rows_loaded,rows_rejected,rows_skipped,
       TIMESTAMPDIFF(SECOND,started_at_utc,finished_at_utc) AS elapsed_seconds
FROM ingest_runs ORDER BY started_at_utc;

-- Q08. Use the SECOND stable view to inspect source metrics for the pilot's row zero.
-- Tables: v_grasp_metric_details and its source tables. Expected five rows with original fields.
SELECT source_grasp_id,metric_name,metric_source_field,metric_value,metric_unit,
       metric_value_state,metric_ingest_run_id
FROM v_grasp_metric_details
WHERE dataset_code='acronym' AND source_object_id=@object_id_original AND source_row_index=0
ORDER BY source_variant_id,metric_name LIMIT 10;
