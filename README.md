# CS430 Team 7 — ACRONYM Database

**Members:** Ananga Tripathee and Aamosh Bikram Thapa

We built a MySQL database for ACRONYM grasp data. The completed database contains 3,946 objects, 4,415 file/scale variants and 8,830,000 candidate grasps.

## 1. Requirements and setup

We used Windows PowerShell, MySQL 8.0.46 and Python 3.13.2. Install MySQL Server and its command-line client, and make sure `mysql`, `python` and `tar` are available in PowerShell.

Run all commands below from the project root. These instructions build a fresh database. If you already have our completed database, do not rebuild or reimport it.

```powershell
python -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r requirements.txt
.\.venv\Scripts\python.exe -c "import h5py, numpy, mysql.connector; print('Environment ready')"
mysql --version
```

The pinned packages are h5py 3.16.0, numpy 2.5.4 and mysql-connector-python 26.10.0.

## 2. Obtain the source data

Download `acronym.tar.gz` using the link supplied in the instructor's allocation release:

https://drive.google.com/file/d/1OjykLD9YmnFdfYpH2qO8yBo-I-22vKwu/view?usp=sharing

Place it in `data`, then extract it:

```powershell
New-Item -ItemType Directory -Force .\data | Out-Null
tar -xzf .\data\acronym.tar.gz -C .\data
```

The resulting files should be under `data/grasps/`. Keep the archive there too.

Use the original instructor allocation at `allocation/team_7.csv`.

The archive contains 8,836 HDF5 files, but only the 4,415 files assigned to Team 7 are imported. Do not edit the allocation or its splits. Source URLs, sizes, checksums and unavailable mesh references are recorded in `docs/SOURCE_INVENTORY.csv`.

The separate mesh files were not downloaded. Their original references remain in the database with `not_downloaded` status.

## 3. Configure MySQL and build the schema

Copy the configuration template and edit the local copy:

```powershell
Copy-Item .\config.example.env .\config.local.env
notepad .\config.local.env
```

Use these settings, replacing `root` if you use another authorized account:

```text
MYSQL_HOST=127.0.0.1
MYSQL_PORT=3306
MYSQL_USER=root
MYSQL_DATABASE=cs430_team7
DATA_ROOT=./data
```

Leave `MYSQL_PASSWORD` unset. The scripts will prompt for it without echo. Existing environment variables override the configuration file.

Start your MySQL server, then build the schema:

```powershell
mysql -u root -p -e "source schema.sql"
```

Use your configured account in place of `root` in the MySQL commands if necessary. The schema creates `cs430_team7`, its 21 tables, reference rows, constraints and nine views.

The schema uses a fixed database name. For an independent rebuild, use an empty MySQL instance where `cs430_team7` does not already contain data. Rerunning the schema does not migrate an older version.

## 4. Check one file and import

First, validate one assigned file without connecting to MySQL:

```powershell
.\.venv\Scripts\python.exe -I etl\import_acronym.py --dry-run --only 1Shelves_160684937ae737ec5057ad0f363d6ddd_0.009562610447288044
```

Then import that pilot file:

```powershell
.\.venv\Scripts\python.exe -I etl\import_acronym.py --only 1Shelves_160684937ae737ec5057ad0f363d6ddd_0.009562610447288044
```

Expect 2,000 grasps, 10,000 metrics, 4,000 validity flags and seven physical properties.

To import the complete allocation:

```powershell
.\.venv\Scripts\python.exe -I etl\import_acronym.py
```

Keep the computer awake and allow several hours. Wait for `RESULT completed | exit 0`, including the final lineage check.

The importer commits one file at a time. Rerunning skips complete, identical files, including the pilot. Changed or incomplete existing files are rejected rather than overwritten. Logs and run summaries are written to `logs/`.

Stored HDF5 paths such as `grasps/<stem>.h5` are relative to `DATA_ROOT`.

## 5. Run queries and validation

`queries.sql` contains the required demonstrations A–H and eight additional queries, Q01–Q08. The two detail views are defined in `schema.sql` and demonstrated by the queries.

```powershell
mysql -u root -p --table cs430_team7 -e "source queries.sql"
```

Some statements aggregate millions of records. To run them individually, open the MySQL monitor and paste complete statements from the file:

```powershell
mysql -u root -p cs430_team7
```

For allocation checks or the complete verification suite:

```powershell
mysql -u root -p --table cs430_team7 -e "source db_checks/allocation_verify.sql"
mysql -u root -p --table cs430_team7 -e "source db_checks/full_verify.sql"
```

The full suite can take substantial time. Existing results are recorded in `docs/validation_report.md` and `docs/VALIDATION_LOG.csv`; completed checks do not need to be repeated on the unchanged database.

Expected final totals:

| Table | Rows |
| --- | ---: |
| objects | 3,946 |
| object_variants | 4,415 |
| object_physical_properties | 30,905 |
| grasps | 8,830,000 |
| grasp_metrics | 44,150,000 |
| grasp_validity_flags | 17,660,000 |

## 6. Export or re-export

Run the exporter after ingestion has finished:

```powershell
.\.venv\Scripts\python.exe -I etl\export_research.py --output-dir exports
```

The output directory must be new or empty. To re-export while keeping existing files, choose a different directory, such as `exports_new`.

The full CSVs require approximately 35.5 GB, in addition to space for the database and source data. The exporter streams rows, reports progress and verifies written counts. Wait for `RESULT completed | full exports`.

| Required file | Expected data rows |
| --- | ---: |
| export_manifest.csv | 44,150,000 |
| object_properties_export.csv | 30,905 |
| scene_links_export.csv | 0 |
| grasp_validity_export.csv | 17,660,000 |
| ingest_runs_export.csv | Depends on import history |
| grasp_configurations_export.csv | 0 |

Scene links and grasp configurations are header-only for our ACRONYM data. Our submitted ingest-history export contains 4,444 rows; a fresh build may have a different count because its run history differs.

`export_summary.json` records the export status, row counts, byte sizes and SHA-256 values. Incomplete files retain the `.part` extension.

## 7. Documentation and testing

The `docs/` folder contains the ERD, group report, contribution record, source inventory, data dictionary, validation report and validation log.

We verified the complete production import, required queries and six full exports. We also passed a one-file fresh-environment smoke test in a separate database. We did not repeat the entire dataset rebuild in that fresh environment.

Raw datasets, `.venv/`, `config.local.env`, backups and smoke-test exports are local working files and are not part of the submission. No password is included in the project.