# ACRONYM importer (`etl/import_acronym.py`)

Loads Team 7's assigned ACRONYM files (`allocation/team_7.csv`, 4,415 HDF5 files) into the
schema defined by `schema.sql` v1.1, following `SHARED_DATABASE_CONTRACT.md` v1.1.

## Script version

`ingest_runs.script_version` records:

- the release tag `RELEASE_TAG` from the script (currently `acronym-etl-v1.0.0`);
- the first 12 hex characters of the script file's own SHA-256;
- when the project is a git repository, ` git:<commit>` (with `-dirty` if the script has
  uncommitted changes).

A run can therefore always be traced to the exact code that produced it, even before git
is set up. Bump `RELEASE_TAG` whenever the importer's behaviour changes.

| Tag | Date | Change |
|---|---|---|
| `acronym-etl-v1.0.0` | 2026-11-30 | First version. |

## Setup

```powershell
.\.venv\Scripts\python.exe -m pip install -r requirements.txt
Copy-Item config.example.env config.local.env   # then edit; it is git-ignored
```

Connection settings come only from environment variables or `config.local.env`. There is
no command-line option for them. If `MYSQL_PASSWORD` is not set, the script prompts for it
without echo. In a non-interactive session with no password set, it stops with an error
rather than waiting.

## Usage

| Command | Effect |
|---|---|
| `--dry-run` | Validates the allocation and the files, and computes the checks. Never connects to MySQL. |
| `--only STEM` (repeatable) | Restricts the run to these allocated files. A file outside the allocation is refused. |
| `--limit N` | Processes the first N selected allocation rows. |
| `--keep-going` | Continues after a rejected file. By default the run stops at the first rejection. |
| `--verify-existing` | For files already loaded, compares every stored value with the source. Allows 1 ulp for JSON numbers (contract 2.4). |
| `--no-archive` | Skips hashing and registering `acronym.tar.gz`. |

Every invocation runs from the project root:

```powershell
.\.venv\Scripts\python.exe -I etl\import_acronym.py --dry-run
```

Exit codes:

| Code | Meaning |
|---|---|
| 0 | Run completed. |
| 1 | Run failed: rejections, files not attempted, lineage gaps, or foreign data. |
| 2 | Fatal before or while loading: allocation, schema, archive, lock or credentials. |
| 3 | Unexpected error. |
| 130 | Interrupted. |

Each run writes these files to `logs/` (git-ignored):

- `<prefix>.log`
- `<prefix>_files.csv`: one row per file, with its SHA-256, grasp count and outcome
- `<prefix>_rejections.csv`: path, key, reason code and reason for each rejected file
- `<prefix>_summary.json`

## What one file produces (one transaction)

| Table | Rows | Notes |
|---|---|---|
| `objects`, `split_assignments` | 1 each, first file of an object only | Later files must match the stored category, mesh path and split. |
| `asset_files` | 1 HDF5 (`available`), plus 1 mesh per object (`not_downloaded`) | Relative paths are under `DATA_ROOT`: `grasps/<stem>.h5`. |
| `ingest_run_files` | 1 per run per file | Also written for files skipped as identical. |
| `object_variants` | 1 | `source_variant_id` = file stem; gripper `franka_panda`; configuration `[0.04]`. |
| `object_physical_properties` | 7 | Raw values; `unit` NULL, `not_stated_in_source`, `present`, exact HDF5 path. |
| `grasps` | N (2,000) | `<stem>:<row>`; 4x4 row-major JSON; frames and unit `unknown`. |
| `grasp_metrics` | 5N | Raw DOUBLE, `present`. |
| `grasp_validity_flags` | 2N | `load_pose_finite`, `load_rotation_orthonormal` (tolerance 1e-4, float64). |

The archive `acronym.tar.gz` is registered once as an `archive` asset. Every run (unless
`--no-archive`) verifies its size and SHA-256 against the verified values built into the script (the same
values quoted in `dataset_sources.retrieval_snapshot`) and records it
in `ingest_run_files`. The allocation CSV is checked against the release `SHA256SUMS`.
Its hash is recorded in the run's `validation_summary`, not in `asset_files`, because the
contract has no `csv` asset kind.

## Reruns, changed files and incomplete imports

| Situation | Result |
|---|---|
| File loaded before, same SHA-256, all rows present | Skipped. The read is recorded for the new run; no data rows are written. |
| Same file name, different SHA-256 | Rejected as `changed_file`. Nothing is written. |
| Loaded variant with missing rows | Rejected as `incomplete_import`. Nothing is written. |
| Stored split, category or mesh differs from the allocation | Rejected as `conflict`. |
| Any MySQL error (constraint, FK, permission) | Whole file rolled back, rejected as `db_error` with the MySQL error text. |
| Process killed | The file in progress is absent, because its transaction never committed. The run row stays `running`. The next run (holding the import lock) marks it `failed` and loads what is missing. |

Two importers cannot run at once, because of a MySQL named lock. Data rows are never
written with `INSERT IGNORE` or an upsert. After every database run, `v_lineage_gaps` must
be empty, and no loaded variant may lie outside the allocation. Otherwise the run ends as
`failed`.

A `changed_file` or `incomplete_import` rejection needs a human decision. The importer
never deletes or overwrites loaded rows, and it runs fine with only SELECT, INSERT and
UPDATE privileges.
