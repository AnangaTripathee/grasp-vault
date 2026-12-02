#!/usr/bin/env python3
"""Import Team 7's assigned ACRONYM HDF5 files into the CS430 shared-contract schema.

Design authority: SHARED_DATABASE_CONTRACT.md v1.1, schema.sql v1.1 and the importer
rules in PROJECT_AUDIT.md section 4.4.

Behaviour
  * Reads only the files listed in allocation/team_7.csv. It never globs data/grasps,
    because that folder also holds other teams' files.
  * Uses one database transaction per HDF5 file. The transaction holds the object (and
    its split and mesh reference) when they are new, the HDF5 asset, the run's
    ingest_run_files row, the variant, 7 properties, N grasps, 5N metrics and 2N
    validity flags. Each file is therefore either fully loaded or absent.
  * Stores raw values only. A pose is the 4x4 float64 matrix as row-major JSON; metrics
    and properties are DOUBLE or JSON. Nothing is rounded or imputed, and no units are
    assumed.
  * Each run gets a new UUIDv4 ingest_run_id. The run records every file it accepted
    (relative path, SHA-256, size) and counts grasps parsed, loaded, rejected and
    skipped. Rejections go to logs/<prefix>_rejections.csv with path, key and reason.
  * Rerun behaviour depends on the stored copy of each file:
      - same SHA-256 and complete row counts: the file is skipped, and its read is
        still recorded for the new run;
      - different SHA-256 (a changed file): rejected;
      - missing rows (an incomplete import): rejected.
    Data rows are never written with INSERT IGNORE or an upsert. Any constraint
    violation rolls the file back, is logged as a rejection, and makes the run end as
    'failed'.
  * After a database run, v_lineage_gaps must return zero rows. Otherwise the run is
    marked 'failed'.
  * --dry-run validates the allocation and the files and never connects to MySQL.

Paths
  Relative paths (asset_files.storage_relpath, ingest_run_files.source_file_relpath)
  are relative to DATA_ROOT, the directory acronym.tar.gz was unpacked into. An HDF5
  file is therefore 'grasps/<stem>.h5', the archive's own inner path (contract
  section 3).

Credentials
  Settings come from environment variables or the git-ignored config.local.env
  (template: config.example.env). There is deliberately no command-line option for the
  password or any other connection setting. If MYSQL_PASSWORD is not set, the password
  is prompted for without echo.
"""
from __future__ import annotations

import argparse
import csv
import getpass
import hashlib
import io
import json
import logging
import math
import os
import re
import shutil
import subprocess
import sys
import time
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path

import h5py
import mysql.connector
import numpy as np

# ---------------------------------------------------------------------------------------
# Version and fixed vocabulary
# ---------------------------------------------------------------------------------------
SCRIPT_NAME = "etl/import_acronym.py"
RELEASE_TAG = "acronym-etl-v1.0.0"   # bump on every behavioural change (see etl/README.md)

TEAM = "7"
DATASET = "acronym"
SOURCE_VERSION = "acronym.tar.gz"
GRIPPER_ID = "franka_panda"
SPLIT_ORIGIN = "primary_object_split_v1"
SPLITS = ("train", "val", "test")
ARCHIVE_NAME = "acronym.tar.gz"
ARCHIVE_SHA256 = "984764bbf352119d9d2a91f1ed5c06a022346536b302d8a4fa61685662a7380c"
ARCHIVE_BYTES = 1713052866
ORTHO_TOL = 1e-4                      # contract 4.7, load_rotation_orthonormal
UNKNOWN = "unknown"                   # frames and translation unit are undocumented (C 5.5)
MAX_EXACT_INT = 2 ** 53

METRICS = (  # contract 4.2: metric_name -> HDF5 path (= metric_definitions.source_field)
    ("acronym_object_in_gripper", "grasps/qualities/flex/object_in_gripper"),
    ("acronym_object_motion_during_closing_linear", "grasps/qualities/flex/object_motion_during_closing_linear"),
    ("acronym_object_motion_during_closing_angular", "grasps/qualities/flex/object_motion_during_closing_angular"),
    ("acronym_object_motion_during_shaking_linear", "grasps/qualities/flex/object_motion_during_shaking_linear"),
    ("acronym_object_motion_during_shaking_angular", "grasps/qualities/flex/object_motion_during_shaking_angular"),
)
PROPERTIES = (  # contract 2.1 / 4.6: property_name, HDF5 path, storage
    ("mass", "object/mass", "scalar"),
    ("density", "object/density", "scalar"),
    ("friction", "object/friction", "scalar"),
    ("scale", "object/scale", "scalar"),
    ("volume", "object/volume", "scalar"),
    ("center_of_mass", "object/com", "json"),
    ("inertia", "object/inertia", "json"),
)
CHECK_FINITE = "load_pose_finite"
CHECK_ORTHO = "load_rotation_orthonormal"
CHECKS = (CHECK_FINITE, CHECK_ORTHO)

# The single key/dtype/shape signature observed in all 4,415 assigned files (audit 7.2).
# None in a shape stands for N, the number of grasps in grasps/transforms.
SIGNATURE = {
    "grasps/transforms": ("float64", (None, 4, 4)),
    "grasps/qualities/flex/object_in_gripper": ("int64", (None,)),
    "grasps/qualities/flex/object_motion_during_closing_linear": ("float64", (None,)),
    "grasps/qualities/flex/object_motion_during_closing_angular": ("float64", (None,)),
    "grasps/qualities/flex/object_motion_during_shaking_linear": ("float64", (None,)),
    "grasps/qualities/flex/object_motion_during_shaking_angular": ("float64", (None,)),
    "gripper/configuration": ("float64", (1,)),
    "gripper/type": ("str", ()),
    "object/com": ("float64", (3,)),
    "object/density": ("float64", ()),
    "object/file": ("str", ()),
    "object/friction": ("float64", ()),
    "object/inertia": ("float64", (3, 3)),
    "object/mass": ("float64", ()),
    "object/scale": ("float64", ()),
    "object/volume": ("float64", ()),
}

ALLOCATION_COLUMNS = ("team", "team_size", "dataset", "unit_type", "source_object_id", "scene_id",
                      "category", "scale", "split", "split_origin", "source_official_split",
                      "source_file", "mesh_reference", "est_grasps", "est_bytes")
SOURCE_FILE_RE = re.compile(r"^acronym\.tar\.gz::(grasps/([^/\\]+)\.h5)$")
SQL_MODE = ("ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE,"
            "ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION")
SUMMARY_MAX_BYTES = 60000             # ingest_runs.validation_summary is TEXT (65,535 bytes)
CONFIG_KEYS = ("MYSQL_HOST", "MYSQL_PORT", "MYSQL_USER", "MYSQL_PASSWORD", "MYSQL_DATABASE", "DATA_ROOT")

log = logging.getLogger("import_acronym")


# ---------------------------------------------------------------------------------------
# Errors
# ---------------------------------------------------------------------------------------
class Fatal(Exception):
    """Stops the whole run (bad allocation, wrong schema, archive mismatch, lock held)."""


class Reject(Exception):
    """Rejects one file. The file's transaction is rolled back and the reason logged."""

    def __init__(self, code: str, detail: str):
        super().__init__(f"{code}: {detail}")
        self.code = code
        self.detail = detail


# ---------------------------------------------------------------------------------------
# Configuration (no credentials on the command line)
# ---------------------------------------------------------------------------------------
@dataclass
class Config:
    host: str
    port: int
    user: str
    database: str
    data_root: Path
    password: str | None
    sources: dict


def read_env_file(path: Path) -> dict:
    values = {}
    for n, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[7:].lstrip()
        key, sep, value = line.partition("=")
        key, value = key.strip(), value.strip()
        if not sep or key not in CONFIG_KEYS:
            raise Fatal(f"{path.name}:{n}: expected one of {', '.join(CONFIG_KEYS)} as KEY=VALUE")
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        values[key] = value
    return values


def load_config(root: Path, config_path: Path | None) -> Config:
    path = config_path or root / "config.local.env"
    file_values = read_env_file(path) if path.is_file() else {}
    if config_path and not path.is_file():
        raise Fatal(f"config file not found: {config_path}")
    merged, sources = {}, {}
    for key in CONFIG_KEYS:
        if key in os.environ:
            merged[key], sources[key] = os.environ[key], "environment"
        elif key in file_values:
            merged[key], sources[key] = file_values[key], path.name
    data_root = Path(merged.get("DATA_ROOT", "./data"))
    if not data_root.is_absolute():
        data_root = (root / data_root).resolve()
    try:
        port = int(merged.get("MYSQL_PORT", "3306"))
    except ValueError:
        raise Fatal("MYSQL_PORT must be an integer") from None
    return Config(host=merged.get("MYSQL_HOST", "127.0.0.1"), port=port,
                  user=merged.get("MYSQL_USER", ""), database=merged.get("MYSQL_DATABASE", ""),
                  data_root=data_root, password=merged.get("MYSQL_PASSWORD"), sources=sources)


# ---------------------------------------------------------------------------------------
# Script version (contract 3: a git commit hash or a release tag)
# ---------------------------------------------------------------------------------------
def script_version(root: Path) -> str:
    me = Path(__file__).resolve()
    version = f"{RELEASE_TAG} script-sha256:{hashlib.sha256(me.read_bytes()).hexdigest()[:12]}"
    git = shutil.which("git")
    if git and (root / ".git").exists():
        try:
            head = subprocess.run([git, "-C", str(root), "rev-parse", "HEAD"], capture_output=True,
                                  text=True, timeout=20, check=True).stdout.strip()
            status = subprocess.run([git, "-C", str(root), "status", "--porcelain", "--", str(me)],
                                    capture_output=True, text=True, timeout=20, check=True).stdout.strip()
            if re.fullmatch(r"[0-9a-f]{40}", head):
                version += f" git:{head}{'-dirty' if status else ''}"
        except (OSError, subprocess.SubprocessError):
            pass
    return version


# ---------------------------------------------------------------------------------------
# Allocation
# ---------------------------------------------------------------------------------------
@dataclass(frozen=True)
class AllocRow:
    line: int
    source_object_id: str
    category: str
    scale: str
    split: str
    source_file: str        # acronym.tar.gz::grasps/<stem>.h5 (asset_files.source_asset_ref)
    relpath: str            # grasps/<stem>.h5, relative to DATA_ROOT
    stem: str               # object_variants.source_variant_id
    mesh_reference: str     # allocation text, e.g. 'meshes/x/y.obj (ShapeNetSem, not downloaded)'
    mesh_path: str          # 'meshes/x/y.obj'
    est_grasps: int
    est_bytes: int


def sha256_file(path: Path) -> tuple[str, int]:
    h, n = hashlib.sha256(), 0
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(8 * 1024 * 1024), b""):
            h.update(chunk)
            n += len(chunk)
    return h.hexdigest(), n


def allocation_checksum(path: Path, sums_path: Path) -> dict:
    sha, size = sha256_file(path)
    info = {"sha256": sha, "bytes": size, "sha256sums": None}
    if sums_path.is_file():
        expected = None
        for line in sums_path.read_text(encoding="utf-8").splitlines():
            parts = line.split()
            if len(parts) == 2 and parts[1].lstrip("*") == path.name:
                expected = parts[0].lower()
        if expected is None:
            raise Fatal(f"{path.name} is not listed in the release SHA256SUMS")
        if expected != sha:
            raise Fatal(f"{path.name} SHA-256 {sha} does not match the release SHA256SUMS ({expected}); "
                        "the instructor allocation must be used unchanged")
        info["sha256sums"] = "match"
    else:
        info["sha256sums"] = "release SHA256SUMS not found; not compared"
    return info


def load_allocation(path: Path) -> list[AllocRow]:
    if not path.is_file():
        raise Fatal(f"allocation file not found: {path}")
    with open(path, newline="", encoding="utf-8") as f:
        reader = csv.DictReader(f)
        missing = [c for c in ALLOCATION_COLUMNS if c not in (reader.fieldnames or [])]
        if missing:
            raise Fatal(f"allocation is missing columns: {missing}")
        raw = list(reader)
    errors, rows = [], []
    for i, r in enumerate(raw, start=2):
        def bad(msg):
            errors.append(f"line {i}: {msg}")
        if r["team"] != TEAM:
            bad(f"team {r['team']!r} is not {TEAM}")
        if r["dataset"] != DATASET or r["unit_type"] != "object_scale_file":
            bad(f"dataset/unit_type {r['dataset']!r}/{r['unit_type']!r}")
        if r["scene_id"] or r["source_official_split"]:
            bad("scene_id and source_official_split must be empty for ACRONYM")
        if r["split"] not in SPLITS or r["split_origin"] != SPLIT_ORIGIN:
            bad(f"split {r['split']!r} / split_origin {r['split_origin']!r}")
        m = SOURCE_FILE_RE.match(r["source_file"])
        if not m:
            bad(f"source_file {r['source_file']!r} is not acronym.tar.gz::grasps/<stem>.h5")
            continue
        relpath, stem = m.group(1), m.group(2)
        if stem != f"{r['category']}_{r['source_object_id']}_{r['scale']}":
            bad(f"file stem {stem!r} is not <category>_<source_object_id>_<scale>")
        if not (stem.isascii() and r["source_object_id"].isascii() and r["source_object_id"]):
            bad("non-ASCII or empty identifier")
        if len(stem) > 240 or len(r["source_object_id"]) > 128:
            bad("identifier too long for the schema")
        mesh_path = r["mesh_reference"].split(" (", 1)[0].strip()
        if not mesh_path:
            bad("empty mesh_reference")
        try:
            est_grasps, est_bytes = int(r["est_grasps"]), int(r["est_bytes"])
        except ValueError:
            bad("est_grasps/est_bytes not integers")
            continue
        rows.append(AllocRow(i, r["source_object_id"], r["category"], r["scale"], r["split"],
                             r["source_file"], relpath, stem, r["mesh_reference"], mesh_path,
                             est_grasps, est_bytes))
    seen, per_object = {}, {}
    for a in rows:
        if a.stem in seen:
            errors.append(f"line {a.line}: duplicate file {a.stem} (also line {seen[a.stem]})")
        seen[a.stem] = a.line
        key = (a.split, a.category, a.mesh_path)
        prev = per_object.setdefault(a.source_object_id, key)
        if prev != key:
            errors.append(f"line {a.line}: object {a.source_object_id} has inconsistent split/category/mesh "
                          f"across its files: {prev} vs {key}")
    if errors:
        raise Fatal("allocation validation failed:\n  " + "\n  ".join(errors[:25]) +
                    (f"\n  ... and {len(errors) - 25} more" if len(errors) > 25 else ""))
    return rows


def select_rows(rows: list[AllocRow], only: list[str], limit: int | None) -> list[AllocRow]:
    if only:
        by_stem = {a.stem: a for a in rows}
        wanted, unknown = [], []
        for item in only:
            stem = item.replace("\\", "/").split("/")[-1]
            stem = stem[:-3] if stem.endswith(".h5") else stem
            (wanted if stem in by_stem else unknown).append(stem)
        if unknown:
            raise Fatal(f"not in Team {TEAM}'s allocation (refusing to read): {unknown}")
        keep = set(wanted)
        rows = [a for a in rows if a.stem in keep]
    if limit is not None:
        rows = rows[:limit]
    return rows


# ---------------------------------------------------------------------------------------
# HDF5 parsing and load-time checks (no database access)
# ---------------------------------------------------------------------------------------
@dataclass
class Parsed:
    alloc: AllocRow
    sha256: str
    size: int
    n: int
    poses: list            # N JSON strings, 4x4 row-major
    metrics: dict          # metric_name -> list[float] (length N)
    properties: list       # (property_name, value_numeric, value_json, source_field)
    gripper_configuration: str
    flags: dict            # check_code -> numpy bool array (length N)
    warnings: list = field(default_factory=list)

    @property
    def stats(self) -> dict:
        oig = self.metrics["acronym_object_in_gripper"]
        return {"object_in_gripper_1": int(sum(1 for v in oig if v == 1.0)),
                "failed_" + CHECK_FINITE: int((~self.flags[CHECK_FINITE]).sum()),
                "failed_" + CHECK_ORTHO: int((~self.flags[CHECK_ORTHO]).sum())}


def _string(ds) -> str:
    v = ds[()]
    if isinstance(v, bytes):
        try:
            return v.decode("utf-8")
        except UnicodeDecodeError:
            raise Reject("hdf5_value", f"{ds.name} is not UTF-8") from None
    if isinstance(v, str):
        return v
    raise Reject("hdf5_signature", f"{ds.name} is not a scalar string")


def _check_signature(f) -> int:
    found, others = {}, []

    def visit(name, obj):
        if isinstance(obj, h5py.Dataset):
            found[name] = obj
        elif not isinstance(obj, h5py.Group):
            others.append(name)
        if len(obj.attrs):
            others.append(f"{name} (attributes)")
    f.visititems(visit)
    if len(f.attrs):
        others.append("/ (attributes)")
    missing, extra = sorted(set(SIGNATURE) - set(found)), sorted(set(found) - set(SIGNATURE))
    if missing or extra or others:
        raise Reject("hdf5_signature", f"missing={missing} unexpected={extra + others}")
    n = found["grasps/transforms"].shape[0] if found["grasps/transforms"].ndim == 3 else -1
    for name, (kind, shape) in SIGNATURE.items():
        ds = found[name]
        if kind == "str":
            ok = h5py.check_string_dtype(ds.dtype) is not None
        else:
            ok = ds.dtype == np.dtype(kind)
        want = tuple(n if s is None else s for s in shape)
        if not ok or ds.shape != want:
            raise Reject("hdf5_signature", f"{name}: dtype {ds.dtype} shape {ds.shape}, expected {kind} {want}")
    if n < 1:
        raise Reject("hdf5_value", "grasps/transforms holds no grasps")
    return n


def orthonormal_flags(T: np.ndarray, finite: np.ndarray) -> np.ndarray:
    """passed = FALSE when max|R^T R - I| > tol or |det R - 1| > tol (float64).
    A non-finite pose cannot be shown to be within tolerance, so it also fails."""
    R = T[:, :3, :3]
    with np.errstate(invalid="ignore", over="ignore"):
        err = np.abs(np.einsum("nji,njk->nik", R, R) - np.eye(3)).max(axis=(1, 2))
        det = np.abs(np.linalg.det(R) - 1.0)
        ok = (err <= ORTHO_TOL) & (det <= ORTHO_TOL)
    return finite & ok


def parse_file(data_root: Path, a: AllocRow) -> Parsed:
    path = data_root / a.relpath
    if not path.is_file():
        raise Reject("missing_file", f"{a.relpath} not found under DATA_ROOT")
    raw = path.read_bytes()             # hash and parse the same bytes (no change in between)
    sha, size = hashlib.sha256(raw).hexdigest(), len(raw)
    try:
        with h5py.File(io.BytesIO(raw), "r") as f:
            return _parse_h5(f, a, sha, size)
    except Reject as e:
        e.sha256, e.size = sha, size
        raise
    except (OSError, KeyError, ValueError, TypeError) as e:
        err = Reject("hdf5_unreadable", f"{type(e).__name__}: {e}")
        err.sha256, err.size = sha, size
        raise err from None


def _parse_h5(f, a: AllocRow, sha: str, size: int) -> Parsed:
    n = _check_signature(f)
    warnings = []
    gtype = _string(f["gripper/type"])
    if gtype != "panda":
        raise Reject("hdf5_value", f"gripper/type is {gtype!r}, expected 'panda' (franka_panda)")
    mesh = _string(f["object/file"])
    if mesh != a.mesh_path:
        raise Reject("allocation_mismatch", f"object/file {mesh!r} != allocation mesh_reference {a.mesh_path!r}")
    if n != a.est_grasps:
        warnings.append(f"{n} grasps in file, allocation est_grasps {a.est_grasps}")
    if size != a.est_bytes:
        warnings.append(f"{size} bytes on disk, allocation est_bytes {a.est_bytes}")

    metrics = {}
    for name, h5path in METRICS:
        arr = f[h5path][()]
        if arr.dtype.kind == "i":
            if np.abs(arr).max(initial=0) > MAX_EXACT_INT:
                raise Reject("hdf5_value", f"{h5path} has integers not exactly representable as DOUBLE")
            values = [float(v) for v in arr.tolist()]
        else:
            if not np.isfinite(arr).all():
                raise Reject("hdf5_value", f"{h5path} has NaN/Inf; DOUBLE cannot store it and the "
                                           "contract defines no sentinel for ACRONYM")
            values = arr.tolist()
        metrics[name] = values

    properties = []
    for name, h5path, kind in PROPERTIES:
        arr = f[h5path][()]
        if not np.isfinite(arr).all():
            raise Reject("hdf5_value", f"{h5path} is NaN/Inf; cannot be stored without loss")
        if kind == "scalar":
            properties.append((name, float(arr), None, h5path))
        else:
            properties.append((name, None, json.dumps(arr.tolist(), allow_nan=False), h5path))
    conf = f["gripper/configuration"][()]
    if not np.isfinite(conf).all():
        raise Reject("hdf5_value", "gripper/configuration is NaN/Inf")

    T = f["grasps/transforms"][()]
    finite = np.isfinite(T).all(axis=(1, 2))
    flags = {CHECK_FINITE: finite, CHECK_ORTHO: orthonormal_flags(T, finite)}
    poses = []
    for i, m in enumerate(T.tolist()):          # float64 -> Python float: exact
        if not finite[i]:                        # schema.sql: NULL at non-finite JSON entries
            m = [[v if math.isfinite(v) else None for v in row] for row in m]
        poses.append(json.dumps(m, allow_nan=False, separators=(",", ":")))
    return Parsed(a, sha, size, n, poses, metrics, properties,
                  json.dumps(conf.tolist(), allow_nan=False), flags, warnings)


# ---------------------------------------------------------------------------------------
# Database
# ---------------------------------------------------------------------------------------
def interactive_terminal() -> bool:
    """True only when a person can answer a prompt. On Windows the NUL device reports
    isatty() == True and getpass reads the console directly, so ask the console API."""
    if not sys.stdin or not sys.stdin.isatty():
        return False
    if os.name == "nt":
        import ctypes
        import msvcrt
        mode = ctypes.c_uint32()
        try:
            handle = msvcrt.get_osfhandle(sys.stdin.fileno())
        except OSError:
            return False
        return bool(ctypes.windll.kernel32.GetConsoleMode(handle, ctypes.byref(mode)))
    return True


def connect(cfg: Config):
    if not cfg.user or not cfg.database:
        raise Fatal("MYSQL_USER and MYSQL_DATABASE must be set (environment or config.local.env)")
    password = cfg.password
    if password is None:
        if not interactive_terminal():
            raise Fatal("MYSQL_PASSWORD is not set and no terminal is available to prompt for it")
        password = getpass.getpass(f"MySQL password for {cfg.user}@{cfg.host}:{cfg.port}: ")
    return mysql.connector.connect(
        host=cfg.host, port=cfg.port, user=cfg.user, password=password, database=cfg.database,
        autocommit=False, raise_on_warnings=True, charset="utf8mb4", collation="utf8mb4_0900_bin",
        time_zone="+00:00", sql_mode=SQL_MODE, use_unicode=True)


def db_error_text(e) -> str:
    return f"MySQL error {getattr(e, 'errno', '?')} ({getattr(e, 'sqlstate', '?')}): {getattr(e, 'msg', e)}"


REQUIRED_TABLES = ("dataset_sources", "grippers", "metric_definitions", "validity_checks", "ingest_runs",
                   "ingest_run_files", "objects", "asset_files", "object_variants", "split_assignments",
                   "object_physical_properties", "grasps", "grasp_metrics", "grasp_validity_flags",
                   "v_lineage_gaps")


def preflight(cur) -> tuple[str, dict]:
    cur.execute("SELECT VERSION(), DATABASE()")
    version, database = cur.fetchone()
    cur.execute("SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA=DATABASE()")
    present = {r[0] for r in cur.fetchall()}
    missing = [t for t in REQUIRED_TABLES if t not in present]
    if missing:
        raise Fatal(f"database {database} lacks {missing}; apply schema.sql v1.1 first")
    cur.execute("SELECT COUNT(*) FROM information_schema.KEY_COLUMN_USAGE WHERE TABLE_SCHEMA=DATABASE() "
                "AND TABLE_NAME='grasp_validity_flags' AND CONSTRAINT_NAME='PRIMARY'")
    if cur.fetchone()[0] != 3:
        raise Fatal("grasp_validity_flags has no 3-column primary key: the database is not schema.sql v1.1")
    cur.execute("SELECT source_version FROM dataset_sources WHERE dataset_code=%s", (DATASET,))
    row = cur.fetchone()
    if not row or row[0] != SOURCE_VERSION:
        raise Fatal("dataset_sources has no 'acronym' row with source_version 'acronym.tar.gz'")
    cur.execute("SELECT dataset_code, gripper_type FROM grippers WHERE gripper_id=%s", (GRIPPER_ID,))
    if cur.fetchone() != (DATASET, "parallel_jaw"):
        raise Fatal("grippers has no franka_panda/acronym/parallel_jaw row")
    cur.execute("SELECT metric_name, metric_id, source_field FROM metric_definitions WHERE dataset_code=%s",
                (DATASET,))
    found = {name: (mid, src) for name, mid, src in cur.fetchall()}
    expected = dict(METRICS)
    if set(found) != set(expected) or any(found[k][1] != expected[k] for k in expected):
        raise Fatal(f"metric_definitions for acronym differ from contract 4.2: {sorted(found)}")
    cur.execute("SELECT check_code, dataset_code, tolerance FROM validity_checks WHERE check_code IN (%s,%s)",
                CHECKS)
    checks = {c: (d, t) for c, d, t in cur.fetchall()}
    if checks.get(CHECK_FINITE, ("x",))[0] is not None or checks.get(CHECK_ORTHO) != (DATASET, ORTHO_TOL):
        raise Fatal(f"validity_checks rows differ from contract 4.7: {checks}")
    return version, {k: v[0] for k, v in found.items()}


def insert_many(cur, sql: str, rows: list, batch: int) -> int:
    for i in range(0, len(rows), batch):
        cur.executemany(sql, rows[i:i + batch])
    return len(rows)


def variant_counts(cur, variant_id: int) -> tuple:
    cur.execute(
        "SELECT (SELECT COUNT(*) FROM grasps WHERE variant_id=%s),"
        " (SELECT COUNT(*) FROM grasp_metrics m JOIN grasps g ON g.grasp_id=m.grasp_id WHERE g.variant_id=%s),"
        " (SELECT COUNT(*) FROM grasp_validity_flags f JOIN grasps g ON g.grasp_id=f.grasp_id"
        "   WHERE g.variant_id=%s AND f.check_code IN (%s,%s)),"
        " (SELECT COUNT(*) FROM grasp_validity_flags f JOIN grasps g ON g.grasp_id=f.grasp_id WHERE g.variant_id=%s),"
        " (SELECT COUNT(*) FROM object_physical_properties WHERE variant_id=%s)",
        (variant_id, variant_id, variant_id, *CHECKS, variant_id, variant_id))
    return tuple(int(x) for x in cur.fetchone())


def check_variant_complete(cur, variant_id: int, p: Parsed):
    got = variant_counts(cur, variant_id)
    want = (p.n, 5 * p.n, 2 * p.n, 2 * p.n, len(PROPERTIES))
    if got != want:
        raise Reject("incomplete_import", f"variant rows (grasps, metrics, flags, all flags, properties) "
                                          f"= {got}, expected {want}")
    cur.execute("SELECT MIN(source_row_index), MAX(source_row_index),"
                " SUM(source_grasp_id <> CONCAT(%s, ':', source_row_index) OR dataset_code<>%s)"
                " FROM grasps WHERE variant_id=%s", (p.alloc.stem, DATASET, variant_id))
    lo, hi, bad = cur.fetchone()
    if (lo, hi) != (0, p.n - 1) or int(bad or 0):
        raise Reject("incomplete_import", f"row indexes {lo}..{hi} / {bad} non-canonical source_grasp_id")


def same_double(a, b) -> bool:
    """Exact, or 1 ulp apart (contract 2.4: MySQL's JSON parser may be 1 ulp away)."""
    if a is None or b is None:
        return a is None and b is None
    a, b = float(a), float(b)
    return a == b or abs(a - b) <= math.ulp(max(abs(a), abs(b)))


def _json(v):
    if isinstance(v, (bytes, bytearray)):
        v = v.decode("utf-8")
    return json.loads(v) if isinstance(v, str) else v


def same_json(stored, source: str) -> bool:
    """Same nesting and lengths, and every number equal within same_double."""
    def eq(x, y):
        if isinstance(x, list) or isinstance(y, list):
            return (isinstance(x, list) and isinstance(y, list) and len(x) == len(y)
                    and all(eq(a, b) for a, b in zip(x, y)))
        return same_double(x, y)
    return eq(_json(stored), json.loads(source))


def compare_stored(cur, variant_id: int, p: Parsed, metric_ids: dict):
    """--verify-existing: compare every stored value of a skipped file with the source."""
    diffs = []
    cur.execute("SELECT property_name, value_numeric, value_json, unit, unit_status, value_state, source_field"
                " FROM object_physical_properties WHERE variant_id=%s", (variant_id,))
    stored = {r[0]: r[1:] for r in cur.fetchall()}
    for name, num, js, src in p.properties:
        s = stored.get(name)
        if (s is None or not same_double(s[0], num) or (js is None) != (s[1] is None)
                or (js is not None and not same_json(s[1], js))
                or s[2:] != (None, "not_stated_in_source", "present", src)):
            diffs.append(f"property {name}")
    cur.execute("SELECT source_row_index, pose_matrix_json, pose_representation, pose_from_frame, pose_to_frame,"
                " translation_unit FROM grasps WHERE variant_id=%s ORDER BY source_row_index", (variant_id,))
    for idx, pose, rep, frm, to, unit in cur.fetchall():
        if (rep, frm, to, unit) != ("6dof_se3", UNKNOWN, UNKNOWN, UNKNOWN) or not same_json(pose, p.poses[idx]):
            diffs.append(f"grasp row {idx}")
    names = {v: k for k, v in metric_ids.items()}
    cur.execute("SELECT g.source_row_index, m.metric_id, m.value_numeric, m.value_state FROM grasp_metrics m"
                " JOIN grasps g ON g.grasp_id=m.grasp_id WHERE g.variant_id=%s", (variant_id,))
    for idx, mid, value, state in cur.fetchall():
        if state != "present" or value != p.metrics[names[mid]][idx]:   # DOUBLE column: exact
            diffs.append(f"metric {names[mid]} row {idx}")
    cur.execute("SELECT g.source_row_index, f.check_code, f.passed FROM grasp_validity_flags f"
                " JOIN grasps g ON g.grasp_id=f.grasp_id WHERE g.variant_id=%s", (variant_id,))
    for idx, code, passed in cur.fetchall():
        if bool(passed) != bool(p.flags[code][idx]):
            diffs.append(f"flag {code} row {idx}")
    if diffs:
        raise Reject("stored_rows_differ", f"{len(diffs)} stored values differ from the source, e.g. {diffs[:5]}")


def get_or_create_object(cur, run_id: str, a: AllocRow, counts: dict) -> int:
    cur.execute("SELECT object_id, source_category, mesh_relpath, object_frame FROM objects"
                " WHERE dataset_code=%s AND source_object_id=%s", (DATASET, a.source_object_id))
    row = cur.fetchone()
    if row:
        if row[1:] != (a.category, a.mesh_path, UNKNOWN):
            raise Reject("conflict", f"objects row for {a.source_object_id} holds {row[1:]}, "
                                     f"allocation/file say {(a.category, a.mesh_path, UNKNOWN)}")
        object_id = row[0]
    else:
        cur.execute("INSERT INTO objects (dataset_code, source_object_id, source_category, mesh_relpath,"
                    " object_frame, ingest_run_id) VALUES (%s,%s,%s,%s,%s,%s)",
                    (DATASET, a.source_object_id, a.category, a.mesh_path, UNKNOWN, run_id))
        object_id = cur.lastrowid
        counts["objects"] += 1
    cur.execute("SELECT dataset_code, split, split_origin, source_official_split FROM split_assignments"
                " WHERE object_id=%s", (object_id,))
    row = cur.fetchone()
    if row:
        if row != (DATASET, a.split, SPLIT_ORIGIN, None):
            raise Reject("conflict", f"stored split {row} differs from the instructor allocation "
                                     f"({a.split}, {SPLIT_ORIGIN}); splits are never changed")
    else:
        cur.execute("INSERT INTO split_assignments (object_id, dataset_code, split, split_origin,"
                    " source_official_split, ingest_run_id) VALUES (%s,%s,%s,%s,NULL,%s)",
                    (object_id, DATASET, a.split, SPLIT_ORIGIN, run_id))
        counts["split_assignments"] += 1
    cur.execute("SELECT object_id, asset_kind, original_location, storage_relpath, sha256, access_status"
                " FROM asset_files WHERE dataset_code=%s AND source_asset_ref=%s", (DATASET, a.mesh_path))
    row = cur.fetchone()
    want = (object_id, "mesh", a.mesh_reference, None, None, "not_downloaded")
    if row:
        if row != want:
            raise Reject("conflict", f"mesh asset {a.mesh_path} holds {row}, expected {want}")
    else:
        cur.execute("INSERT INTO asset_files (dataset_code, object_id, asset_kind, original_location,"
                    " source_asset_ref, storage_relpath, sha256, size_bytes, access_status, ingest_run_id)"
                    " VALUES (%s,%s,'mesh',%s,%s,NULL,NULL,NULL,'not_downloaded',%s)",
                    (DATASET, object_id, a.mesh_reference, a.mesh_path, run_id))
        counts["asset_files"] += 1
    return object_id


def load_parsed(conn, run_id: str, p: Parsed, metric_ids: dict, batch: int, verify_existing: bool,
                counts: dict) -> str:
    """One transaction for one HDF5 file. Returns 'loaded' or 'skipped'; raises Reject."""
    a = p.alloc
    local = {k: 0 for k in counts}
    cur = conn.cursor()
    try:
        cur.execute("SELECT asset_id, object_id, asset_kind, storage_relpath, sha256, size_bytes, access_status"
                    " FROM asset_files WHERE dataset_code=%s AND source_asset_ref=%s", (DATASET, a.source_file))
        asset = cur.fetchone()
        cur.execute("SELECT variant_id, object_id, source_asset_id FROM object_variants"
                    " WHERE dataset_code=%s AND source_variant_id=%s", (DATASET, a.stem))
        variants = cur.fetchall()

        if asset:                                            # loaded before: verify, then skip
            asset_id, obj_id, kind, relpath, sha, size, access = asset
            if (kind, relpath, access) != ("hdf5", a.relpath, "available"):
                raise Reject("conflict", f"asset {a.source_file} is {(kind, relpath, access)}")
            if (sha, size) != (p.sha256, p.size):
                raise Reject("changed_file", f"file changed since it was loaded: stored sha256 {sha} "
                                             f"({size} bytes), file now {p.sha256} ({p.size} bytes)")
            if len(variants) != 1 or variants[0][2] != asset_id:
                raise Reject("incomplete_import", f"HDF5 asset {asset_id} has {len(variants)} variant rows")
            variant_id = variants[0][0]
            if get_or_create_object(cur, run_id, a, local) != obj_id or any(local.values()):
                raise Reject("incomplete_import", "object, split or mesh rows of a loaded file were missing")
            check_variant_complete(cur, variant_id, p)
            if verify_existing:
                compare_stored(cur, variant_id, p, metric_ids)
            cur.execute("INSERT INTO ingest_run_files (ingest_run_id, asset_id, source_file_relpath,"
                        " source_file_sha256, source_file_bytes) VALUES (%s,%s,%s,%s,%s)",
                        (run_id, asset_id, a.relpath, p.sha256, p.size))
            conn.commit()
            counts["ingest_run_files"] += 1
            return "skipped"

        if variants:
            raise Reject("conflict", f"variant {a.stem} exists without its HDF5 asset row")
        object_id = get_or_create_object(cur, run_id, a, local)
        cur.execute("INSERT INTO asset_files (dataset_code, object_id, asset_kind, original_location,"
                    " source_asset_ref, storage_relpath, sha256, size_bytes, access_status, ingest_run_id)"
                    " VALUES (%s,%s,'hdf5',%s,%s,%s,%s,%s,'available',%s)",
                    (DATASET, object_id, a.source_file, a.source_file, a.relpath, p.sha256, p.size, run_id))
        asset_id = cur.lastrowid
        local["asset_files"] += 1
        cur.execute("INSERT INTO ingest_run_files (ingest_run_id, asset_id, source_file_relpath,"
                    " source_file_sha256, source_file_bytes) VALUES (%s,%s,%s,%s,%s)",
                    (run_id, asset_id, a.relpath, p.sha256, p.size))
        local["ingest_run_files"] += 1
        cur.execute("INSERT INTO object_variants (dataset_code, object_id, source_variant_id, source_asset_id,"
                    " gripper_id, source_gripper_configuration, expected_grasps, ingest_run_id)"
                    " VALUES (%s,%s,%s,%s,%s,%s,%s,%s)",
                    (DATASET, object_id, a.stem, asset_id, GRIPPER_ID, p.gripper_configuration,
                     a.est_grasps, run_id))
        variant_id = cur.lastrowid
        local["object_variants"] += 1
        local["object_physical_properties"] += insert_many(
            cur, "INSERT INTO object_physical_properties (variant_id, property_name, value_numeric, value_json,"
                 " unit, unit_status, value_state, source_field, source_asset_id, ingest_run_id)"
                 " VALUES (%s,%s,%s,%s,NULL,'not_stated_in_source','present',%s,%s,%s)",
            [(variant_id, name, num, js, src, asset_id, run_id) for name, num, js, src in p.properties], batch)
        local["grasps"] += insert_many(
            cur, "INSERT INTO grasps (dataset_code, variant_id, source_grasp_id, source_row_index,"
                 " pose_representation, pose_matrix_json, pose_from_frame, pose_to_frame, translation_unit,"
                 " ingest_run_id) VALUES (%s,%s,%s,%s,'6dof_se3',%s,%s,%s,%s,%s)",
            [(DATASET, variant_id, f"{a.stem}:{i}", i, p.poses[i], UNKNOWN, UNKNOWN, UNKNOWN, run_id)
             for i in range(p.n)], batch)
        cur.execute("SELECT source_row_index, grasp_id FROM grasps WHERE variant_id=%s ORDER BY source_row_index",
                    (variant_id,))
        ids = [gid for _, gid in cur.fetchall()]
        if len(ids) != p.n:
            raise Reject("db_error", f"read back {len(ids)} grasp ids, expected {p.n}")
        local["grasp_metrics"] += insert_many(
            cur, "INSERT INTO grasp_metrics (grasp_id, metric_id, dataset_code, value_numeric, value_state,"
                 " ingest_run_id) VALUES (%s,%s,%s,%s,'present',%s)",
            [(ids[i], metric_ids[name], DATASET, values[i], run_id)
             for name, values in p.metrics.items() for i in range(p.n)], batch)
        local["grasp_validity_flags"] += insert_many(
            cur, "INSERT INTO grasp_validity_flags (grasp_id, check_code, scene_id, source_value, passed,"
                 " ingest_run_id) VALUES (%s,%s,NULL,NULL,%s,%s)",
            [(ids[i], code, int(bool(p.flags[code][i])), run_id) for code in CHECKS for i in range(p.n)], batch)
        check_variant_complete(cur, variant_id, p)
        conn.commit()
        for k, v in local.items():
            counts[k] += v
        return "loaded"
    except BaseException as e:          # Reject, MySQL errors, KeyboardInterrupt: undo the whole file
        try:
            conn.rollback()
        except mysql.connector.Error as rb:
            log.error("rollback failed: %s", db_error_text(rb))
        if isinstance(e, mysql.connector.Error):
            raise Reject("db_error", db_error_text(e)) from None
        raise
    finally:
        cur.close()


def register_archive(conn, run_id: str, archive: tuple, counts: dict):
    sha, size = archive
    cur = conn.cursor()
    try:
        cur.execute("SELECT asset_id, asset_kind, storage_relpath, sha256, size_bytes FROM asset_files"
                    " WHERE dataset_code=%s AND source_asset_ref=%s", (DATASET, ARCHIVE_NAME))
        row = cur.fetchone()
        if row:
            if row[1:] != ("archive", ARCHIVE_NAME, sha, size):
                raise Fatal(f"stored archive asset {row} does not match {ARCHIVE_NAME} on disk")
            asset_id = row[0]
        else:
            cur.execute("INSERT INTO asset_files (dataset_code, object_id, asset_kind, original_location,"
                        " source_asset_ref, storage_relpath, sha256, size_bytes, access_status, ingest_run_id)"
                        " VALUES (%s,NULL,'archive',%s,%s,%s,%s,%s,'available',%s)",
                        (DATASET, ARCHIVE_NAME, ARCHIVE_NAME, ARCHIVE_NAME, sha, size, run_id))
            asset_id = cur.lastrowid
            counts["asset_files"] += 1
        cur.execute("INSERT INTO ingest_run_files (ingest_run_id, asset_id, source_file_relpath,"
                    " source_file_sha256, source_file_bytes) VALUES (%s,%s,%s,%s,%s)",
                    (run_id, asset_id, ARCHIVE_NAME, sha, size))
        conn.commit()
        counts["ingest_run_files"] += 1
    except BaseException:
        conn.rollback()
        raise
    finally:
        cur.close()


def mark_stale_runs(conn, now) -> list:
    """Runs of this script still 'running' while we hold the import lock ended abnormally."""
    cur = conn.cursor()
    try:
        cur.execute("SELECT ingest_run_id FROM ingest_runs WHERE script_name=%s AND run_status='running'",
                    (SCRIPT_NAME,))
        stale = [r[0] for r in cur.fetchall()]
        note = json.dumps({"status_note": "process ended without finishing; marked failed by a later run "
                                          "holding the import lock. Rows it committed are complete per file."})
        for rid in stale:
            cur.execute("UPDATE ingest_runs SET run_status='failed', finished_at_utc=GREATEST(started_at_utc, %s),"
                        " validation_summary=COALESCE(validation_summary, %s)"
                        " WHERE ingest_run_id=%s AND run_status='running'", (now, note, rid))
        conn.commit()
        return stale
    finally:
        cur.close()


def final_checks(conn, alloc: list[AllocRow]) -> dict:
    cur = conn.cursor()
    try:
        log.info("checking v_lineage_gaps (can take minutes on a fully loaded database)")
        cur.execute("SELECT table_name, row_id, source_key, ingest_run_id, problem FROM v_lineage_gaps LIMIT 6")
        sample = [list(map(str, r)) for r in cur.fetchall()]
        gaps = 0
        if sample:
            cur.execute("SELECT COUNT(*) FROM v_lineage_gaps")
            gaps = int(cur.fetchone()[0])
        cur.execute("SELECT source_variant_id FROM object_variants WHERE dataset_code=%s", (DATASET,))
        loaded = {r[0] for r in cur.fetchall()}
        stems = {a.stem for a in alloc}
        foreign = sorted(loaded - stems)
        cur.execute("SELECT COUNT(*) FROM objects o LEFT JOIN split_assignments s ON s.object_id=o.object_id"
                    " WHERE o.dataset_code=%s AND s.object_id IS NULL", (DATASET,))
        no_split = int(cur.fetchone()[0])
        cur.execute("SELECT COUNT(*) FROM ingest_runs WHERE run_status='running'")
        running = int(cur.fetchone()[0])
        conn.commit()
        return {"lineage_gaps": gaps, "lineage_gap_sample": sample,
                "allocation_files": len(stems), "allocation_files_loaded": len(loaded & stems),
                "variants_not_in_allocation": len(foreign), "variants_not_in_allocation_sample": foreign[:5],
                "objects_without_split": no_split, "runs_still_running_incl_this": running}
    finally:
        cur.close()


# ---------------------------------------------------------------------------------------
# Run driver
# ---------------------------------------------------------------------------------------
def utcnow():
    return datetime.now(timezone.utc).replace(tzinfo=None)


def bounded_json(summary: dict) -> str:
    text = json.dumps(summary, sort_keys=True, default=str)
    for key in ("rejections", "warnings", "lineage_gap_sample", "variants_not_in_allocation_sample"):
        if len(text.encode()) <= SUMMARY_MAX_BYTES:
            break
        if isinstance(summary.get(key), list):
            summary[key] = summary[key][:3] + [f"... truncated; see {summary.get('log_prefix')}"]
            text = json.dumps(summary, sort_keys=True, default=str)
    return text[:SUMMARY_MAX_BYTES]


def parse_args(argv):
    ap = argparse.ArgumentParser(
        description="Import Team 7's ACRONYM allocation (one transaction per HDF5 file).", allow_abbrev=False)
    ap.add_argument("--dry-run", action="store_true",
                    help="validate the allocation and files only; never connects to MySQL")
    ap.add_argument("--only", action="append", default=[], metavar="STEM",
                    help="load only this allocated file (stem, <stem>.h5 or grasps/<stem>.h5); repeatable")
    ap.add_argument("--limit", type=int, metavar="N", help="process only the first N selected allocation rows")
    ap.add_argument("--keep-going", action="store_true",
                    help="continue after a rejected file (default: stop at the first rejection)")
    ap.add_argument("--verify-existing", action="store_true",
                    help="for files already loaded, compare every stored value with the source file")
    ap.add_argument("--no-archive", action="store_true",
                    help=f"do not hash/register {ARCHIVE_NAME} (e.g. when it is not kept under DATA_ROOT)")
    ap.add_argument("--batch-size", type=int, default=1000, metavar="ROWS", help="rows per INSERT (default 1000)")
    ap.add_argument("--allocation", type=Path, default=Path("allocation/team_7.csv"),
                    help="allocation CSV, relative to the project root (default allocation/team_7.csv)")
    ap.add_argument("--config", type=Path, help="settings file (default config.local.env); no secrets on the CLI")
    ap.add_argument("--log-dir", type=Path, default=Path("logs"), help="log directory (default logs/)")
    args = ap.parse_args(argv)
    if args.limit is not None and args.limit < 1:
        ap.error("--limit must be >= 1")
    if not 1 <= args.batch_size <= 50000:
        ap.error("--batch-size must be between 1 and 50000")
    return args


def main(argv=None) -> int:
    args = parse_args(argv)
    root = Path(__file__).resolve().parent.parent
    run_id = str(uuid.uuid4())
    mode = "dryrun" if args.dry_run else "import"
    log_dir = args.log_dir if args.log_dir.is_absolute() else root / args.log_dir
    log_dir.mkdir(parents=True, exist_ok=True)
    prefix = f"acronym_{mode}_{utcnow():%Y%m%dT%H%M%SZ}_{run_id[:8]}"
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s",
                        handlers=[logging.StreamHandler(sys.stdout),
                                  logging.FileHandler(log_dir / f"{prefix}.log", encoding="utf-8")])
    try:
        return run(args, root, run_id, log_dir, prefix)
    except Fatal as e:
        log.error("FATAL: %s", e)
        return 2


def run(args, root: Path, run_id: str, log_dir: Path, prefix: str) -> int:
    started = utcnow()
    cfg = load_config(root, args.config)
    version = script_version(root)
    alloc_path = args.allocation if args.allocation.is_absolute() else root / args.allocation
    sums = root / "Project Instructions" / "student_allocation_release_2026-11-05" / "SHA256SUMS"
    alloc_info = allocation_checksum(alloc_path, sums)
    alloc = load_allocation(alloc_path)
    selected = select_rows(alloc, args.only, args.limit)
    log.info("%s run %s | %s | allocation %d rows (sha256 %s, %s) | selected %d | DATA_ROOT from %s",
             "DRY-RUN" if args.dry_run else "IMPORT", run_id, version, len(alloc), alloc_info["sha256"][:12],
             alloc_info["sha256sums"], len(selected), cfg.sources.get("DATA_ROOT", "default ./data"))
    if not cfg.data_root.is_dir():
        raise Fatal("DATA_ROOT does not exist (set DATA_ROOT in config.local.env)")

    archive = None
    if not args.no_archive:
        apath = cfg.data_root / ARCHIVE_NAME
        if not apath.is_file():
            raise Fatal(f"{ARCHIVE_NAME} not found under DATA_ROOT; use --no-archive if it is kept elsewhere")
        log.info("hashing %s ...", ARCHIVE_NAME)
        archive = sha256_file(apath)
        if archive != (ARCHIVE_SHA256, ARCHIVE_BYTES):
            raise Fatal(f"{ARCHIVE_NAME} is {archive}, expected ({ARCHIVE_SHA256}, {ARCHIVE_BYTES})")

    counts = {k: 0 for k in ("objects", "split_assignments", "asset_files", "ingest_run_files",
                             "object_variants", "object_physical_properties", "grasps", "grasp_metrics",
                             "grasp_validity_flags")}
    tallies = {"parsed": 0, "loaded": 0, "rejected": 0, "skipped": 0}
    files = {"loaded": 0, "skipped_identical": 0, "validated_dry_run": 0, "rejected": 0, "not_attempted": 0}
    flag_failures = {c: 0 for c in CHECKS}
    warnings, rejections = [], []
    summary = {"mode": "dry_run" if args.dry_run else "import", "log_prefix": f"logs/{prefix}",
               "count_unit": "rows_* count grasps (rows of grasps/transforms); rows_inserted counts table rows",
               "allocation": {"relpath": alloc_path.relative_to(root).as_posix() if alloc_path.is_relative_to(root)
                              else alloc_path.name, "rows": len(alloc), **alloc_info},
               "selection": {"only": args.only, "limit": args.limit, "selected_files": len(selected)},
               "archive": {"relpath": ARCHIVE_NAME, "sha256": archive[0], "bytes": archive[1]} if archive
               else "not checked (--no-archive)"}

    conn = metric_ids = None
    status, exit_code, final = "failed", 1, {}
    rej_f = open(log_dir / f"{prefix}_rejections.csv", "w", newline="", encoding="utf-8")
    files_f = open(log_dir / f"{prefix}_files.csv", "w", newline="", encoding="utf-8")
    rej_w, files_w = csv.writer(rej_f), csv.writer(files_f)
    rej_w.writerow(["ingest_run_id", "source_file_relpath", "key", "reason_code", "reason"])
    files_w.writerow(["ingest_run_id", "source_file_relpath", "source_object_id", "split", "sha256", "bytes",
                      "grasps", "outcome", "object_in_gripper_1", "failed_" + CHECK_FINITE,
                      "failed_" + CHECK_ORTHO, "note"])
    try:
        if not args.dry_run:
            conn = connect(cfg)
            cur = conn.cursor()
            cur.execute("SELECT GET_LOCK(%s, 0)", (f"{cfg.database}.import_acronym",))
            if cur.fetchone()[0] != 1:
                raise Fatal("another import holds the import lock; not starting")
            mysql_version, metric_ids = preflight(cur)
            cur.close()
            stale = mark_stale_runs(conn, started)
            if stale:
                log.warning("marked %d stale 'running' run(s) as failed: %s", len(stale), stale)
                summary["stale_runs_marked_failed"] = stale
            cur = conn.cursor()
            cur.execute("INSERT INTO ingest_runs (ingest_run_id, script_name, script_version, started_at_utc,"
                        " mysql_version, run_status) VALUES (%s,%s,%s,%s,%s,'running')",
                        (run_id, SCRIPT_NAME, version, started, mysql_version))
            conn.commit()
            cur.close()
            log.info("ingest run %s recorded as 'running' (MySQL %s, database %s)", run_id, mysql_version,
                     cfg.database)
            if archive:
                register_archive(conn, run_id, archive, counts)

        t0 = time.time()
        for k, a in enumerate(selected, 1):
            outcome, note, p, rej_sha, rej_size = None, "", None, "", ""
            try:
                p = parse_file(cfg.data_root, a)
                tallies["parsed"] += p.n
                if args.dry_run:
                    outcome = "validated_dry_run"
                else:
                    outcome = load_parsed(conn, run_id, p, metric_ids, args.batch_size, args.verify_existing, counts)
                    outcome = "skipped_identical" if outcome == "skipped" else outcome
                files[outcome] += 1
                if outcome == "loaded":
                    tallies["loaded"] += p.n
                    for c in CHECKS:
                        flag_failures[c] += int((~p.flags[c]).sum())
                elif outcome == "skipped_identical":
                    tallies["skipped"] += p.n
                else:
                    for c in CHECKS:
                        flag_failures[c] += int((~p.flags[c]).sum())
                for w in p.warnings:
                    warnings.append(f"{a.relpath}: {w}")
                note = "; ".join(p.warnings)
            except Reject as e:
                outcome, note = "rejected", f"{e.code}: {e.detail}"
                files["rejected"] += 1
                tallies["rejected"] += p.n if p else 0
                rejections.append({"file": a.relpath, "reason": note})
                rej_w.writerow([run_id, a.relpath, a.stem, e.code, e.detail])
                rej_f.flush()
                log.error("REJECTED %s: %s", a.relpath, note)
                rej_sha, rej_size = getattr(e, "sha256", ""), getattr(e, "size", "")
            stats = p.stats if p else {}
            files_w.writerow([run_id, a.relpath, a.source_object_id, a.split,
                              p.sha256 if p else rej_sha, p.size if p else rej_size,
                              p.n if p else "", outcome, stats.get("object_in_gripper_1", ""),
                              stats.get("failed_" + CHECK_FINITE, ""), stats.get("failed_" + CHECK_ORTHO, ""), note])
            if outcome == "rejected" and not args.keep_going:
                files["not_attempted"] = len(selected) - k
                log.error("stopping at the first rejection (use --keep-going to continue)")
                break
            if k % 50 == 0 or k == len(selected):
                rate = k / max(time.time() - t0, 1e-9)
                log.info("%d/%d files | %s | %.2f files/s", k, len(selected), files, rate)

        if not args.dry_run:
            final = final_checks(conn, alloc)
            summary.update(final)
        problems = []
        if files["rejected"]:
            problems.append(f"{files['rejected']} file(s) rejected")
        if files["not_attempted"]:
            problems.append(f"{files['not_attempted']} file(s) not attempted")
        if final.get("lineage_gaps"):
            problems.append(f"v_lineage_gaps returned {final['lineage_gaps']} row(s)")
        if final.get("variants_not_in_allocation"):
            problems.append(f"{final['variants_not_in_allocation']} loaded variant(s) are not in the allocation")
        if final.get("objects_without_split"):
            problems.append(f"{final['objects_without_split']} object(s) without a split")
        status = "failed" if problems else "completed"
        exit_code = 1 if problems else 0
        summary["problems"] = problems
    except KeyboardInterrupt:
        log.error("interrupted; the current file was rolled back")
        summary["problems"] = ["interrupted by user"]
        exit_code = 130
    except Fatal as e:
        log.error("FATAL: %s", e)
        summary["problems"] = [f"fatal: {e}"]
        exit_code = 2
    except Exception as e:
        log.exception("unexpected error")
        summary["problems"] = [f"unexpected {type(e).__name__}: {db_error_text(e)}"]
        exit_code = 3
    finally:
        rej_f.close()
        files_f.close()
        summary.update({"files": files, "rows_inserted": counts, "load_time_flags_failed": flag_failures,
                        "warnings": warnings[:20], "warnings_total": len(warnings),
                        "rejections": rejections[:20], "rejections_total": len(rejections)})
        finished = utcnow()
        if conn is not None and getattr(conn, "is_connected", lambda: False)():
            try:
                cur = conn.cursor()
                cur.execute("SELECT run_status FROM ingest_runs WHERE ingest_run_id=%s", (run_id,))
                if cur.fetchone():
                    cur.execute("UPDATE ingest_runs SET finished_at_utc=%s, run_status=%s, rows_parsed=%s,"
                                " rows_loaded=%s, rows_rejected=%s, rows_skipped=%s, validation_summary=%s"
                                " WHERE ingest_run_id=%s",
                                (finished, status, tallies["parsed"], tallies["loaded"], tallies["rejected"],
                                 tallies["skipped"], bounded_json(dict(summary)), run_id))
                    conn.commit()
                cur.execute("DO RELEASE_LOCK(%s)", (f"{cfg.database}.import_acronym",))
                cur.close()
            except Exception as e:   # the run row stays 'running'; the next run marks it failed
                log.error("could not finalise ingest_runs row: %s", db_error_text(e))
                exit_code = exit_code or 3
            finally:
                conn.close()
        summary.update({"ingest_run_id": run_id, "script_name": SCRIPT_NAME, "script_version": version,
                        "started_at_utc": started.isoformat() + "Z", "finished_at_utc": finished.isoformat() + "Z",
                        "run_status": status if not args.dry_run else ("passed" if exit_code == 0 else "failed"),
                        "rows_parsed": tallies["parsed"], "rows_loaded": tallies["loaded"],
                        "rows_rejected": tallies["rejected"], "rows_skipped": tallies["skipped"]})
        (log_dir / f"{prefix}_summary.json").write_text(json.dumps(summary, indent=2, sort_keys=True, default=str),
                                                        encoding="utf-8")
        log.info("RESULT %s | exit %d | files %s | grasps parsed %d loaded %d skipped %d rejected %d | "
                 "flags failed %s | logs/%s_*", summary["run_status"], exit_code, files, tallies["parsed"],
                 tallies["loaded"], tallies["skipped"], tallies["rejected"], flag_failures, prefix)
        for p in summary.get("problems", []):
            log.error("problem: %s", p)
    return exit_code


if __name__ == "__main__":
    sys.exit(main())
