#!/usr/bin/env python3
"""Stream the six CS430 research CSVs from schema v1.1's export views
(the two large files via view-equivalent direct SELECTs with a streaming plan; see DIRECT_SQL).

Database access is read-only. No schema changes or database records are written.
Run samples first; run full exports only after full_verify.sql passes and no ETL
is running. Final CSVs can occupy tens of GB. No source datasets are copied.
"""
from __future__ import annotations
import argparse
import csv
import datetime as dt
import getpass
import hashlib
import json
import math
import os
from pathlib import Path
import shutil
import sys
import time

SPECS = [
 ('export_manifest.csv','v_export_manifest',
 'source_name,source_version,source_object_id,source_grasp_id,gripper_id,mesh_relpath,grasp_pose_relpath_or_json,pose_representation,pose_from_frame,pose_to_frame,translation_unit,metric_name,metric_value,metric_unit,metric_direction,metric_invalid_flag,metric_value_state,source_file_relpath,source_file_sha256,source_scene_id,source_observation_ref,split,split_origin,source_official_split,ingest_run_id',
 'SELECT COUNT(*) FROM grasp_metrics'),
 ('object_properties_export.csv','v_object_properties_export',
 'source_name,source_version,source_object_id,source_variant_id,property_name,value,value_json,unit,unit_status,value_state,source_field,source_file_relpath,source_file_sha256,ingest_run_id',
 'SELECT COUNT(*) FROM object_physical_properties'),
 ('scene_links_export.csv','v_scene_links_export',
 'source_name,source_version,source_scene_id,scene_kind,source_official_split,source_object_id,source_object_index,membership_basis,ingest_run_id',
 'SELECT COUNT(*) FROM scene_objects'),
 ('grasp_validity_export.csv','v_grasp_validity_export',
 'source_name,source_version,source_object_id,source_grasp_id,check_code,check_origin,source_scene_id,source_value,passed,ingest_run_id',
 'SELECT COUNT(*) FROM grasp_validity_flags'),
 ('ingest_runs_export.csv','v_ingest_runs_export',
 'ingest_run_id,script_name,script_version,started_at_utc,finished_at_utc,mysql_version,source_file_relpath,source_file_sha256,source_file_bytes,rows_parsed,rows_loaded,rows_rejected,validation_summary',
 'SELECT COUNT(*) FROM v_ingest_runs_export'),
 ('grasp_configurations_export.csv','v_grasp_configurations_export',
 'source_name,source_version,source_object_id,source_grasp_id,gripper_id,stage,root_tx,root_ty,root_tz,root_qw,root_qx,root_qy,root_qz,joint_values_json,source_file_relpath,ingest_run_id',
 'SELECT COUNT(*) FROM grasp_configurations'),
]
BOOL_COLUMNS={'passed','metric_invalid_flag'}

# The two large files use direct SELECTs equivalent to their views (same inner/outer joins,
# same expressions, metric-row ingest_run_id), but with a fixed join order: scan grasps in
# primary-key order and use PK lookups for everything else. NO_BNL() (query-scoped) stops
# MySQL from building a hash table over grasps x metrics/flags before the first row, which
# is what the view's plan did. split_assignments is a LEFT JOIN on its PK, so leaving it
# out of the validity query cannot add or remove rows (the view does not output it).
DIRECT_SQL={
 'v_export_manifest':"""SELECT /*+ NO_BNL() */ STRAIGHT_JOIN g.dataset_code AS source_name,ds.source_version,
  o.source_object_id,g.source_grasp_id,v.gripper_id,o.mesh_relpath,
  CASE WHEN g.pose_representation='floating_hand_qpos' THEN 'grasp_configurations_export.csv'
       WHEN g.pose_representation='planar_image' THEN CAST(g.planar_parameters_json AS CHAR)
       ELSE CAST(g.pose_matrix_json AS CHAR) END AS grasp_pose_relpath_or_json,
  g.pose_representation,g.pose_from_frame,g.pose_to_frame,g.translation_unit,
  md.metric_name,gm.value_numeric AS metric_value,md.unit AS metric_unit,
  md.preferred_direction AS metric_direction,(gm.value_state='invalid_sentinel') AS metric_invalid_flag,
  gm.value_state AS metric_value_state,a.storage_relpath AS source_file_relpath,a.sha256 AS source_file_sha256,
  sc.source_scene_id,ob.source_observation_ref,sp.split,sp.split_origin,sp.source_official_split,gm.ingest_run_id
 FROM grasps g
 JOIN grasp_metrics gm FORCE INDEX (PRIMARY) ON gm.grasp_id=g.grasp_id
 JOIN metric_definitions md ON md.metric_id=gm.metric_id
 JOIN object_variants v ON v.variant_id=g.variant_id
 JOIN objects o ON o.object_id=v.object_id
 JOIN dataset_sources ds ON ds.dataset_code=g.dataset_code
 JOIN grippers gr ON gr.gripper_id=v.gripper_id
 JOIN asset_files a ON a.asset_id=v.source_asset_id
 LEFT JOIN split_assignments sp ON sp.object_id=o.object_id
 LEFT JOIN observations ob ON ob.observation_id=g.observation_id
 LEFT JOIN scenes sc ON sc.scene_id=ob.scene_id""",
 'v_grasp_validity_export':"""SELECT /*+ NO_BNL() */ STRAIGHT_JOIN g.dataset_code AS source_name,ds.source_version,
  o.source_object_id,g.source_grasp_id,f.check_code,c.check_origin,s.source_scene_id,f.source_value,f.passed,
  f.ingest_run_id
 FROM grasps g
 JOIN grasp_validity_flags f FORCE INDEX (PRIMARY) ON f.grasp_id=g.grasp_id
 JOIN validity_checks c ON c.check_code=f.check_code
 JOIN object_variants v ON v.variant_id=g.variant_id
 JOIN objects o ON o.object_id=v.object_id
 JOIN dataset_sources ds ON ds.dataset_code=g.dataset_code
 JOIN grippers gr ON gr.gripper_id=v.gripper_id
 JOIN asset_files a ON a.asset_id=v.source_asset_id
 LEFT JOIN scenes s ON s.scene_id=f.scene_id""",
}

def export_sql(view: str) -> str:
    return DIRECT_SQL.get(view,'SELECT * FROM '+view)

def read_settings(root: Path) -> dict[str,str]:
    cfg={}
    path=root/'config.local.env'
    if path.exists():
        for line in path.read_text(encoding='utf-8-sig').splitlines():
            line=line.strip()
            if not line or line.startswith('#'): continue
            if '=' not in line: raise ValueError('Invalid config line (expected KEY=value)')
            k,v=line.split('=',1);v=v.strip()
            if len(v)>=2 and v[0]==v[-1] and v[0] in ('"',"'"):v=v[1:-1]
            cfg[k.strip()]=v
    for k in ('MYSQL_HOST','MYSQL_PORT','MYSQL_USER','MYSQL_PASSWORD','MYSQL_DATABASE'):
        if k in os.environ:cfg[k]=os.environ[k]
    cfg.setdefault('MYSQL_HOST','127.0.0.1');cfg.setdefault('MYSQL_PORT','3306')
    cfg.setdefault('MYSQL_DATABASE','cs430_team7')
    if not cfg.get('MYSQL_USER'):raise ValueError('Set MYSQL_USER in config.local.env or the environment')
    if 'MYSQL_PASSWORD' not in cfg:
        if not sys.stdin.isatty():raise ValueError('No password and no interactive terminal; run in PowerShell')
        cfg['MYSQL_PASSWORD']=getpass.getpass('MySQL password: ')
    return cfg

def serialize_row(headers: list[str], row: tuple) -> list[str]:
    result=[]
    for name,value in zip(headers,row):
        if value is None: result.append('');continue
        if name in BOOL_COLUMNS:
            if value not in (0,1,False,True): raise ValueError('Non-Boolean value in '+name)
            result.append('true' if bool(value) else 'false');continue
        if isinstance(value,dt.datetime):
            if value.tzinfo is not None:value=value.astimezone(dt.timezone.utc).replace(tzinfo=None)
            result.append(value.isoformat(timespec='microseconds')+'Z');continue
        if isinstance(value,(bytes,bytearray)):value=value.decode('utf-8')
        if isinstance(value,float):
            if not math.isfinite(value):raise ValueError('Nonfinite numeric SQL value in '+name)
            # The source object_in_gripper array is integral 0/1. Other doubles use repr.
            if (name=='metric_value' and value in (0.0,1.0)
                    and row[headers.index('metric_name')]=='acronym_object_in_gripper'):
                result.append(str(int(value)))
            else:result.append(repr(value))
        else:result.append(str(value))
    return result

def stream_csv(cursor, headers: list[str], path: Path, batch_size: int=1000) -> tuple[int,str,int]:
    """Write bounded batches. Hash exactly the bytes written without a second disk read."""
    class HashingText:
        def __init__(self,raw):self.raw=raw;self.digest=hashlib.sha256();self.bytes=0
        def write(self,s):
            b=s.encode('utf-8');self.raw.write(b);self.digest.update(b);self.bytes+=len(b);return len(s)
    count=0;start=last=time.monotonic()
    with path.open('xb') as raw:
        stream=HashingText(raw);writer=csv.writer(stream,lineterminator='\n')
        writer.writerow(headers)
        while True:
            batch=cursor.fetchmany(batch_size)
            if not batch:break
            for row in batch:writer.writerow(serialize_row(headers,row))
            count+=len(batch)
            if time.monotonic()-last>=30:
                if shutil.disk_usage(path.parent).free<1024**3:raise ValueError('Less than 1 GiB free during export')
                last=time.monotonic();el=last-start
                print(f'{path.name}: {count:,} rows written | {count/el:,.0f} rows/s | {el/60:.1f} min elapsed',
                      flush=True)
        raw.flush()
        return count,stream.digest.hexdigest(),stream.bytes

def export_all(conn, output: Path, sample_rows: int | None) -> dict:
    if output.exists() and any(output.iterdir()):raise ValueError('Output directory must be new or empty: '+str(output))
    output.mkdir(parents=True,exist_ok=True)
    cur=conn.cursor()
    cur.execute("SELECT COUNT(*) FROM ingest_runs WHERE run_status='running'")
    if cur.fetchone()[0]:raise ValueError('An ingest run is still running; stop and investigate before exporting')
    cur.execute('SELECT DISTINCT dataset_code FROM objects')
    if any(r[0]!='acronym' for r in cur.fetchall()):raise ValueError('This Team 7 exporter expects only ACRONYM data')
    report={'mode':'sample' if sample_rows else 'full','started_at_utc':dt.datetime.now(dt.timezone.utc).isoformat(),
            'status':'running','headers_source':'Instructions section 16; schema v1.1 export views','files':[]}
    try:
        for filename,view,header,count_sql in SPECS:
            headers=header.split(',')
            cur.execute(export_sql(view)+' LIMIT 0')
            actual=[x[0] for x in cur.description]
            cur.fetchall()
            if actual!=headers:raise ValueError('View header differs from required order: '+view)
            # Read base-table counts, not huge joined export-view counts.
            if sample_rows is None:
                print(f'{filename}: counting base rows ({count_sql})',flush=True)
                cur.execute(count_sql)
            else:
                cur.execute(f'SELECT COUNT(*) FROM ({export_sql(view)} LIMIT {sample_rows}) AS sample_count')
            expected=int(cur.fetchone()[0])
            if sample_rows is not None:expected=min(expected,sample_rows)
            if shutil.disk_usage(output).free<1024**3:raise ValueError('Less than 1 GiB free; stop before disk exhaustion')
            cur.close();cur=conn.cursor(buffered=False)
            sql=export_sql(view)
            if sample_rows is not None:sql+=' LIMIT '+str(sample_rows)
            print('Exporting '+filename+(' (SAMPLE)' if sample_rows else '')+f' | expected {expected:,} rows',flush=True)
            cur.execute(sql)
            partial=output/(filename+'.part')
            n,digest,size=stream_csv(cur,headers,partial)
            if n!=expected:raise ValueError(f'{filename}: view exported {n} rows; base records require {expected}')
            # Refuse overwrite; output directory was checked empty and each name is unique.
            partial.rename(output/filename)
            report['files'].append({'file':filename,'view':view,
                                    'query':'direct SELECT equivalent to view' if view in DIRECT_SQL else 'view',
                                    'rows':n,'expected_rows':expected,
                                    'bytes':size,'sha256':digest,'header_matches':True})
            print(f'{filename}: {n:,} rows, {size:,} bytes, verified',flush=True)
        report['status']='completed'
        return report
    except BaseException as exc:
        report['status']='failed';report['error_type']=type(exc).__name__
        # Do not include exception details that might expose connection credentials.
        raise
    finally:
        report['finished_at_utc']=dt.datetime.now(dt.timezone.utc).isoformat()
        (output/'export_summary.json').write_text(json.dumps(report,indent=2)+'\n',encoding='utf-8')
        try:cur.close()
        except Exception:pass  # A failed unbuffered stream may still have unread server rows.

def main() -> int:
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output-dir',default='exports')
    parser.add_argument('--sample-rows',type=int,help='Sample only: never use these files as final exports')
    args=parser.parse_args();root=Path(__file__).resolve().parents[1]
    if args.sample_rows is not None and args.sample_rows<=0:parser.error('--sample-rows must be positive')
    output=Path(args.output_dir)
    if not output.is_absolute():output=root/output
    output=output.resolve()
    if args.sample_rows and output==root/'exports':parser.error('Use a separate directory, e.g. exports_sample, for samples')
    conn=None
    try:
        import mysql.connector
        cfg=read_settings(root)
        conn=mysql.connector.connect(host=cfg['MYSQL_HOST'],port=int(cfg['MYSQL_PORT']),user=cfg['MYSQL_USER'],
             password=cfg['MYSQL_PASSWORD'],database=cfg['MYSQL_DATABASE'],charset='utf8mb4',autocommit=True)
        cur=conn.cursor();cur.execute("SET time_zone='+00:00'");cur.close()
        # One consistent read-only snapshot for all six files. Run with ETL idle.
        conn.start_transaction(consistent_snapshot=True,readonly=True)
        report=export_all(conn,output,args.sample_rows);conn.rollback()
        print('RESULT completed | '+report['mode']+' exports | '+str(output),flush=True)
        return 0
    except KeyboardInterrupt:
        print('Export interrupted; completed files and .part files are retained. Use a new output directory for a retry.',file=sys.stderr)
        return 130
    except Exception as exc:
        # Avoid printing server exceptions with possible account/host details.
        print(f'Export failed ({type(exc).__name__}): {exc}',file=sys.stderr)
        return 1
    finally:
        if conn is not None:
            try:conn.close()
            except Exception:pass

if __name__=='__main__':raise SystemExit(main())