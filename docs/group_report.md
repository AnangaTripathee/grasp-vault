# Team 7 — ACRONYM Database Project

**Team members:** Ananga Tripathee and Aamosh Bikram Thapa  
**Database:** MySQL 8.0.46  
**Import and export environment:** Python 3.13.2

## 1. Project scope and outcome

We built a relational database for the ACRONYM data assigned to Team 7. Our goal was to preserve the original grasp candidates, measurements, object identities and allocation splits while making the data easier to query and export.

The downloaded archive contained 8,836 HDF5 files, but our allocation contained 4,415 files. We imported only the files listed in `allocation/team_7.csv`. We kept the original allocation unchanged and checked it against the supplied checksum information before importing.

Our completed database contains:

| Data | Verified records |
| --- | ---: |
| Unique objects | 3,946 |
| Object variants / assigned HDF5 files | 4,415 |
| Candidate grasps | 8,830,000 |
| Source metric values | 44,150,000 |
| Physical-property records | 30,905 |
| Load-time validity flags | 17,660,000 |

Our final schema contains 21 tables, 187 columns, 45 foreign keys, 45 CHECK constraints and nine views. We completed the required query demonstrations, eight additional queries and all six research exports.

## 2. Why we designed the database this way

### Separating objects from file and scale variants

We found that an HDF5 file does not always represent a different object. The same mesh can appear in multiple files at different scales.

We therefore separated `objects` from `object_variants`. An object represents the original mesh identity, while a variant represents an individual source file and its scale-specific information.

Our queries found:

| Variants per object | Objects |
| --- | ---: |
| One | 3,477 |
| Two | 469 |

This distinction explains why we have 3,946 objects but 4,415 assigned files. Treating every file as a different object would inflate object counts and repeat shared metadata.

We attached physical properties to variants because properties such as mass, volume and inertia can depend on the particular scaled instance.

### Separating grasps, metrics and validity checks

Each assigned file contains 2,000 candidate grasps. We stored each candidate in `grasps`, with its source row index and original pose.

We stored source measurements separately in `grasp_metrics`, with their meanings in `metric_definitions`. This allows one grasp to have multiple measurements without repeating its pose or object information for every metric.

We also separated source measurements from the checks performed during loading. `grasp_validity_flags` records our pose checks; it does not replace or rewrite the source quality measurements.

This matters because a mathematically valid pose and a successful simulated grasp describe different things.

### Keeping object-level splits

We stored the instructor's split in `split_assignments`, with one assignment per object. Every variant of that object inherits the same split.

We chose this design to prevent different scales of the same object from being placed in different train, validation or test groups. We did not generate new splits.

### Keeping file and import provenance

We used three tables to record where the data came from:

- `asset_files` identifies source files and mesh references.
- `ingest_runs` records each import attempt, its version, timestamps, status and counts.
- `ingest_run_files` records the path, SHA-256 and byte size of each file read during a run.

This lets us trace a stored measurement back to its source file and import attempt. Internal numeric keys simplify relationships inside the database, while the exports retain the required source-facing identifiers.

### Keeping shared-contract extensions

Our schema also contains tables for scenes, observations, hand configurations and reference information required by the shared design.

Team 7 imported ACRONYM only. We did not invent Dex-Net scenes or BODex configurations to populate those tables. Fixed reference rows for the other datasets are reference metadata, not imported examples.

We left `hand_joints` empty because the authoritative joint-limit reference DDL was unavailable. We did not invent limits, and this did not prevent the ACRONYM import.

## 3. Normalization and 3NF justification

We organized the logical model around separate facts: object identity, source-file variant, grasp pose, metric definition, metric value, physical property, split assignment and import history.

The main functional dependencies are:

| Determinant | Dependent information |
| --- | --- |
| `(dataset_code, source_object_id)` | Object identity and metadata |
| `variant_id` | Parent object, source file and gripper information |
| `(variant_id, property_name)` | Property value and its interpretation |
| `(variant_id, source_row_index)` | Candidate grasp identity and pose |
| `metric_id` | Metric name, meaning, unit description and evaluation method |
| `(grasp_id, metric_id)` | A grasp's value for that metric |
| `object_id` in `split_assignments` | Object-level split |
| `ingest_run_id` | Import execution metadata |

These separations support a 3NF-oriented logical design. For example, a metric's meaning belongs to its definition rather than being repeated with every measurement. An object's category belongs to the object rather than being copied into millions of grasp rows.

The decomposition reduces update, insertion and deletion anomalies. Changing a metric description does not require updating its measurement rows, and storing another grasp does not require repeating the object's metadata.

We made a few deliberate physical redundancies, so we do not claim that every implemented table is strictly in 3NF:

- Some child tables repeat `dataset_code` even though the parent identifies the dataset. We use composite foreign keys to prevent relationships between records from different datasets.
- Some property and configuration records retain `source_asset_id` alongside their parent identifiers to enforce file provenance.
- `source_grasp_id` preserves the required external identity even though we can reconstruct it from the variant stem and row index.
- Generated keys, including `scene_key`, support uniqueness rules. `scene_key` maps a NULL scene reference to zero so duplicate non-scene-specific flags cannot bypass the primary key.

We accepted these controlled redundancies to enforce integrity and preserve the required research interface. We documented them rather than describing the entire physical schema as fully normalized.

We kept pose matrices, center-of-mass vectors and inertia tensors as structured JSON values. These are source-defined arrays, not unrelated lists of entities. Keeping their structure preserves their original ordering and avoids creating a separate row for every matrix element. The schema checks pose dimensions, and the importer checks the source values.

## 4. Import decisions and recovery

We used one transaction per HDF5 file. Each file's related records are committed together, including its variant, properties, grasps, metrics and validity flags. If loading fails during a file, that file is rolled back.

We chose file-level transactions because the dataset is large. Restarting should not require discarding every previously completed file.

We tested rerun behavior using our pilot file. Its first import loaded 2,000 grasps. Running it again loaded zero new grasps and skipped the same 2,000 records.

We also observed an interruption during the first full-import attempt. That attempt had committed 22 additional files before its current file was rolled back. The resumed import then:

- Skipped 23 complete files, including the original pilot.
- Loaded the remaining 4,392 files.
- Parsed 8,830,000 grasps.
- Loaded 8,784,000 new grasps.
- Skipped 46,000 existing grasps.
- Reported zero rejected grasps.

The final database total is 8,830,000 grasps. We did not add parsed counts across reruns, because those counts include records read more than once.

We retained the interrupted run as failed history. Its committed records still have valid provenance; a failed run status does not mean that every file from that run was rolled back.

## 5. Data-quality findings

### Unknown units and coordinate frames

Our coordinate query found all 8,830,000 grasps recorded with `unknown` source frame, destination frame and translation unit.

All seven physical properties were present for every variant, but their unit status was `not_stated_in_source`. Each property had 4,415 records.

We preserved these unknowns explicitly. We did not infer metres, kilograms or coordinate conventions from field names or numeric magnitudes. Metric unit descriptions also retain their documented meaning, such as `none` or `not stated in source`.

### Negative physical values

Our negative-value query returned four records across two variants:

| Variant | Property | Stored value |
| --- | --- | ---: |
| Barstool, object `d4fd2dd6e3407f0f5a2aa419fded589d` | mass | -0.0007823464 |
| Same Barstool variant | volume | -0.0000052156 |
| Table, object `2e7a2d47040a0d4e35836c728d324152` | mass | -0.0097451407 |
| Same Table variant | volume | -0.0000649676 |

We treated these as source-data anomalies. We preserved their values and source-field references rather than replacing them with zero, taking absolute values or removing the associated grasps.

### Mesh availability

Our asset query confirmed:

| Asset kind | Availability | Records |
| --- | --- | ---: |
| Archive | Available | 1 |
| Assigned HDF5 files | Available | 4,415 |
| Mesh references | Not downloaded | 3,946 |

The mesh paths are source references. They do not mean that the mesh files exist locally. We kept unavailable mesh hashes and sizes NULL rather than inventing them.

### Source identity and numeric representation

We preserved source object identifiers as text rather than assuming every identifier has a fixed format.

We also kept the exact filename stem as the variant identity. The scale written in a filename can have a different precision from the raw HDF5 scale value, so we retained both in their respective roles instead of rebuilding filenames from rounded values.

### Source quality versus loading validity

For `acronym_object_in_gripper`, our aggregate query returned:

| Values | Minimum | Maximum | Mean |
| ---: | ---: | ---: | ---: |
| 8,830,000 | 0 | 1 | 0.647972027180068 |

Approximately 64.80% of candidates have a source value of 1. We interpret this as the dataset's simulated object-in-gripper outcome, not a real-world success guarantee or proof of force closure.

Our separate load-time checks returned:

| Check | Passing records | Failing records |
| --- | ---: | ---: |
| Pose values finite | 8,830,000 | 0 |
| Rotation orthonormal within the configured tolerance | 8,830,000 | 0 |

Passing these checks does not imply that every grasp has a positive source quality outcome.

## 6. Validation and query results

We verified the allocation, schema, relationships and completeness using the validation scripts and the required SQL demonstrations.

Our results confirmed:

- All 4,415 assigned variants were present, with no unexpected variants or objects.
- All 3,946 objects retained their assigned splits.
- Every variant contained 2,000 grasps and seven properties.
- Every grasp had the five expected metrics and two validity flags.
- No duplicate natural object or ACRONYM grasp identities were found.
- No referenced ingest-run identifiers were missing.
- No orphan metric or validity-flag records were found.
- No import remained in the running state.
- The expected unique identity indexes were installed.

The object splits were:

| Split | Objects | Variants |
| --- | ---: | ---: |
| Train | 3,181 | 3,565 |
| Validation | 387 | 430 |
| Test | 378 | 420 |

We completed validation checks V01–V15, with the missing-run check V13 covered by the equivalent F3 query.

We executed the required SQL demonstrations A–G and all eight additional queries Q01–Q08. We demonstrated `v_grasp_details` through the joined object/grasp and pose queries, and `v_grasp_metric_details` through the pilot object's metric query. The six completed exports provide the output required by demonstration H.

## 7. Export decisions and results

Our initial full manifest export did not begin producing useful output promptly. Its query plan showed a hash-table build over the large metric side before results could stream.

We revised the two large export SELECT statements to control join order and use primary-key access with a query-scoped `NO_BNL()` hint. We retained the required output fields, serialization and provenance semantics. The other export projections continued to use their views.

We streamed results in bounded batches, calculated checksums while writing and used `.part` files until row-count verification completed. This avoided loading the full result into memory or rereading the large CSV solely to calculate its checksum.

The completed full exports were:

| File | Verified data rows |
| --- | ---: |
| `export_manifest.csv` | 44,150,000 |
| `object_properties_export.csv` | 30,905 |
| `scene_links_export.csv` | 0 |
| `grasp_validity_export.csv` | 17,660,000 |
| `ingest_runs_export.csv` | 4,444 |
| `grasp_configurations_export.csv` | 0 |

The manifest contains one row per grasp and metric, so its row count is five times the grasp count.

We included header-only scene-link and configuration files because those data are not applicable to our ACRONYM import. We did not add artificial rows to make the files nonempty.

The exporter completed successfully and verified its written row counts. Final byte sizes and SHA-256 values are recorded in `exports/export_summary.json`.

## 8. Fresh-environment smoke test and limitations

We performed a separate one-file smoke test using a fresh Python environment and an empty database named `cs430_team7_smoke`.

We built the schema, imported one real assigned HDF5 file and checked:

| Record type | Expected and observed |
| --- | ---: |
| Objects | 1 |
| Variants | 1 |
| Physical properties | 7 |
| Grasps | 2,000 |
| Metrics | 10,000 |
| Validity flags | 4,000 |
| Lineage gaps | 0 |

We then ran the exporter in full mode against that small database. All six files were produced, and their headers and row counts matched the expected results. The smoke test finished with:

`summary status=completed mode=full
OK  export_manifest.csv: header_match=True rows=10000 summary_rows=10000 expected=10000
OK  object_properties_export.csv: header_match=True rows=7 summary_rows=7 expected=7
OK  scene_links_export.csv: header_match=True rows=0 summary_rows=0 expected=0
OK  grasp_validity_export.csv: header_match=True rows=4000 summary_rows=4000 expected=4000
OK  ingest_runs_export.csv: header_match=True rows=2 summary_rows=2 expected=2
OK  grasp_configurations_export.csv: header_match=True rows=0 summary_rows=0 expected=0
RESULT PASS`.
