# Team 7 — Validation Report

**Members:** Ananga Tripathee and Aamosh Bikram Thapa  
**Database:** `cs430_team7`  
**MySQL version:** 8.0.46

## 1. What we checked

We checked that our database contains the complete Team 7 ACRONYM allocation, preserves the assigned object splits and source identities, and exports the required research files.

We used the importer logs, database verification results, query outputs and export results as evidence. We also tested the import and export process in a separate fresh environment using one assigned file.

## 2. Source and allocation checks

The downloaded archive contained 8,836 HDF5 files. Our allocation contained 4,415 files representing 3,946 unique objects, and we imported only those assigned files.

The importer confirmed that the allocation checksum matched and verified the source archive checksum. Our database checks found:

| Check | Result |
| --- | --- |
| Missing assigned variants | 0 |
| Source metadata mismatches | 0 |
| Unexpected variants | 0 |
| Unexpected objects | 0 |
| Missing or incorrect object splits | 0 |

We preserved the instructor's object-level splits:

| Split | Objects | Assigned files |
| --- | ---: | ---: |
| Train | 3,181 | 3,565 |
| Validation | 387 | 430 |
| Test | 378 | 420 |
| **Total** | **3,946** | **4,415** |

## 3. Parsed, loaded, skipped and rejected records

The importer's row counters refer to **grasps**, not the combined number of records inserted into every SQL table.

| Import attempt | Parsed | Newly loaded | Skipped | Rejected | Outcome |
| --- | ---: | ---: | ---: | ---: | --- |
| One-file pilot | 2,000 | 2,000 | 0 | 0 | Completed |
| Identical pilot rerun | 2,000 | 0 | 2,000 | 0 | Completed |
| Interrupted full import | 48,000 | 44,000 | 2,000 | 0 | Interrupted; current file rolled back |
| Resumed full import | 8,830,000 | 8,784,000 | 46,000 | 0 | Completed |

The resumed import loaded 4,392 files and skipped 23 files that were already complete. It finished with `RESULT completed | exit 0`.

The interrupted run parsed 2,000 grasps from its current file that were not committed. Those records were rolled back rather than classified as rejected. The resumed run read that file again.

We did not add parsed counts across attempts because reruns read some records more than once. The final unique grasp total is:

**2,000 + 44,000 + 8,784,000 = 8,830,000 grasps.**

The pilot rerun confirmed that identical data were skipped without creating duplicate records.

## 4. Final database completeness

| Record type | Expected | Observed | Result |
| --- | ---: | ---: | --- |
| Objects | 3,946 | 3,946 | PASS |
| Object variants | 4,415 | 4,415 | PASS |
| Physical properties | 30,905 | 30,905 | PASS |
| Grasps | 8,830,000 | 8,830,000 | PASS |
| Metric values | 44,150,000 | 44,150,000 | PASS |
| Validity flags | 17,660,000 | 17,660,000 | PASS |

The grouped completeness checks found:

- 2,000 grasps per assigned file, with zero bad variants.
- Seven physical properties per variant, with zero bad variants.
- Five expected metric values per grasp, with zero bad groups.
- Two validity flags per grasp, with zero bad groups.

We also confirmed the installed structure: 21 tables, 187 columns, 45 foreign keys, 45 CHECK constraints and nine views.

## 5. Integrity and validity results

| Check | Observed result |
| --- | --- |
| Duplicate natural object identities | None found |
| Duplicate ACRONYM grasp identities | None found |
| Missing referenced ingest runs | None found |
| Orphan metric records | 0 |
| Orphan validity flags | 0 |
| Inconsistent file snapshots | 0 |
| Unfinished import runs | 0 |
| Unexpected non-ACRONYM data | 0 |
| Required unique identity indexes | Present |

The load-time validity outcomes were:

| Check | Passed | Failed |
| --- | ---: | ---: |
| `load_pose_finite` | 8,830,000 | 0 |
| `load_rotation_orthonormal` | 8,830,000 | 0 |

These checks validate the loaded poses. We kept their outcomes separate from the source grasp-quality measurements.

The saved `logs/full_verify.txt` contains V01–V12. We completed the remaining checks separately: F3 covered the missing-run check V13, V14 found no orphan metrics or flags, and V15 confirmed the unique indexes.

## 6. Data-quality findings

We found several conditions that needed to be recorded rather than silently corrected:

- All 8,830,000 grasps have explicitly unknown coordinate frames and translation units.
- All seven physical properties are present for every variant, but their units are recorded as `not_stated_in_source`.
- Four negative mass/volume values occur across two variants. We retained the source values and their field references.
- All 3,946 mesh references are marked `not_downloaded`; their unavailable sizes and checksums remain NULL.

Our source-metric query found 8,830,000 values for `acronym_object_in_gripper`, with minimum 0, maximum 1 and mean 0.647972027180068. This is a simulated source outcome, not the result of our load-time validity checks.

## 7. Exported records

The full export completed successfully. The exporter checked the written row counts against the database counts and calculated byte sizes and SHA-256 values while writing.

| Export file | Expected rows | Written rows | Bytes | Result |
| --- | ---: | ---: | ---: | --- |
| `export_manifest.csv` | 44,150,000 | 44,150,000 | 32,021,919,296 | PASS |
| `object_properties_export.csv` | 30,905 | 30,905 | 11,687,810 | PASS |
| `scene_links_export.csv` | 0 | 0 | 144 | PASS |
| `grasp_validity_export.csv` | 17,660,000 | 17,660,000 | 3,497,796,834 | PASS |
| `ingest_runs_export.csv` | 4,444 | 4,444 | 7,990,041 | PASS |
| `grasp_configurations_export.csv` | 0 | 0 | 185 | PASS |

The manifest contains one row per grasp and metric, so its 44,150,000 rows represent 8,830,000 grasps with five metrics each.

The scene-link and configuration files contain headers only because these records are not applicable to our ACRONYM data. The ingest-runs export contains run/file history, not one row per grasp or one row per run.

The earlier export attempt was interrupted. The replacement full export completed, and the successful files are now stored in `exports/`. The final export metadata are recorded in `exports/export_summary.json`.

## 8. Fresh-environment smoke test

We created a fresh Python environment and built the schema in a separate empty database, `cs430_team7_smoke`. We reused the existing verified source data and imported only the assigned pilot file.

| Check | Expected | Observed |
| --- | ---: | ---: |
| Objects | 1 | 1 |
| Variants | 1 | 1 |
| Physical properties | 7 | 7 |
| Grasps | 2,000 | 2,000 |
| Metrics | 10,000 | 10,000 |
| Validity flags | 4,000 | 4,000 |
| Lineage gaps | 0 | 0 |

We then exported all six files in full mode from this small database. The checker confirmed matching headers and counts: 10,000 manifest rows, seven properties, 4,000 flags, two ingest-history rows and header-only scene/configuration files.

The smoke test finished with `RESULT PASS`.

This demonstrates the setup, schema, one-file import and export process in a fresh environment. 

## 9. Evidence retained

We retained the import logs, per-file records and run summaries in `logs/`, along with `logs/full_verify.txt`. The final export summary is in `exports/export_summary.json`.

We executed the required query demonstrations A–G and Q01–Q08 successfully. The completed six-file export fulfills demonstration H. The separately executed query and validation results were reviewed from their terminal outputs; we did not enable a transcript for those statements.