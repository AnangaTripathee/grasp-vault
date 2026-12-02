# Team 7 — Group Contributions

**Members:** Ananga Tripathee and Aamosh Bikram Thapa

## 1. Setup: MySQL 8 and Python virtual environment

Ananga configured MySQL 8.0.46 and created the project's Python virtual environment. He installed h5py, NumPy and mysql-connector-python and confirmed that the required modules imported successfully.

## 2. Team allocation: team_7.csv only

Both of us used`allocation/team_7.csv` to identify our assigned source files and preserve the instructor's object-level splits. This restricted our import to 4,415 files representing 3,946 objects, rather than all 8,836 files in the archive.

Evidence:

![Allocation check](evidence/02_allocation_check.png)

## 3. Download, checksum verification and dry run

Ananga downloaded and extracted `acronym.tar.gz`. He ran the one-file dry run, which verified the archive and allocation checksums, parsed 2,000 grasps and reported zero rejected records without connecting to MySQL.

**Evidence:** `logs/acronym_dryrun_20261130T224052Z_5648ffea.log` and the corresponding summary JSON.

![Archive extraction](evidence/03_archive_extracted.png)

The extraction screenshot supports the download/extraction step. Checksum and dry-run results are recorded in the logs.

## 4. Inspect sample HDF5 data

Ananga inspected a sample file using h5py to identify its datasets, shapes and data types. We found 2,000 candidate transforms per file, each a 4-by-4 matrix, along with five quality arrays, physical properties and gripper metadata.

Our assigned ACRONYM data used HDF5, so NPZ/NPY inspection was not applicable.

**Evidence:** the source inspection returned `grasps/transforms (2000, 4, 4) float64` and five quality datasets with shape `(2000,)`. The source-field mappings are reflected in `etl/import_acronym.py` and the data dictionary.

## 5. Design the ERD and schema.sql

Aamosh separated mesh objects from file/scale variants, and kept grasp poses, source metrics, physical properties, validity checks and provenance in distinct tables. Aamosh developed the ERD and schema with primary keys, foreign keys, uniqueness rules and CHECK constraints.

**Evidence:** `schema.sql`, the final ERD PDF and the verified structure of 21 tables, 187 columns, 45 foreign keys, 45 CHECK constraints and nine views.

## 6. ETL batch import

Ananga ran the pilot, checked identical-file reruns and completed the assigned-file import. The importer used batched inserts and file-level transactions so an interruption rolled back the current file while preserving previously committed files.

The resumed run loaded 4,392 files and skipped 23 complete files, producing the final total of 8,830,000 grasps with zero rejected records.

**Evidence:** `etl/import_acronym.py` and `logs/acronym_import_20261201T033459Z_17e6d4ba_summary.json`.

![Import completed at 05:46](evidence/06_import_completed_0546.png)

## 7. Validation checklist

Aamosh checked allocation coverage, splits, per-file grasp counts, property and metric completeness, validity flags, file snapshots and import history. Aamosh also checked duplicate identities, missing run references and orphan records.

The completed checks found no missing assigned variants, incorrect splits, duplicate identities, orphan metrics or orphan validity flags.

Evidence: 

![Schema and allocation checks](evidence/07_schema_allocation_checks.png)

This screenshot records V01 and V02; the remaining results are documented in the validation report.

![Database counts](evidence/07_database_counts.png)

## 8. SQL A–H, eight additional queries and two views

Ananga executed the required query demonstrations and eight additional queries. These examined counts, joins, poses, source metrics, unknown units, duplicate identities, provenance, validity outcomes, splits, categories and source anomalies.

We demonstrated `v_grasp_details` through the object/grasp and pose queries, and `v_grasp_metric_details` through the pilot metric query. The six completed exports fulfilled demonstration H.

**Evidence:** `queries.sql`, labels A–H and Q01–Q08. Verified results include 3,946 objects, 8,830,000 grasps, no duplicate natural identities and five metrics for the pilot's first grasp.

## 9. Export the six research CSVs

Aamosh and Ananga tpgether produced all six required CSVs with the prescribed fields and source identities. We revised the large export queries to stream efficiently, retained bounded-memory writing and verified the written row counts.

The final exports contained 44,150,000 manifest rows, 30,905 property rows, 17,660,000 validity rows and 4,444 ingest-history rows. Scene links and grasp configurations were header-only because they were not applicable to our ACRONYM data.

**Evidence:** `etl/export_research.py`, the six CSVs in `exports/` and `exports/export_summary.json`. The terminal finished with `RESULT completed | full exports`.

![CSV export results](evidence/09_export_csv.png)

## 10. Fresh-environment rebuild smoke test

Ananga ran a test using a fresh Python environment and a separate empty database, `cs430_team7_smoke`. He built the schema, imported one assigned file and verified 2,000 grasps, 10,000 metrics, 4,000 flags, seven properties and zero lineage gaps.

All six small-database exports passed their header and row-count checks. This was a one-file fresh-environment smoke test, not a repeated full-scale rebuild.

**Evidence:**

![Fresh environment test — part 1](evidence/10_FreshEnvTest_1.png)

![Fresh environment test — part 2](evidence/10_FreshEnvTest_2.png)

## 11. Five-to-seven-minute presentation — November 12

**Slide preparation: Aamosh Bikram Thapa**  
**Presenters: Ananga Tripathee and Aamosh Bikram Thapa**

Aamosh prepared the presentation slides, and both members attended and presented on November 12. We explained the allocation, our interpretation of the source data, the environment setup and the work remaining at that stage.

## 12. Final package, folder organization and documentation

**Lead: Ananga Tripathee**

Ananga and Aamosh organized the project folder, moved earlier backups and audit material outside the working submission folder. We prepared the group report, validation report and contribution record and coordinated the remaining README, inventory and data dictionary work.

We kept the completed exports together and separated submission files from local datasets, virtual environments, credentials and smoke-test output.