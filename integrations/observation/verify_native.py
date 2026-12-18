#!/usr/bin/env python3
"""Synthetic installed-Journal check; no raw telemetry or private data printed."""
import argparse
from contextlib import closing
import json
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import tempfile
import time


def guest_fixture(root,name):
    with tempfile.TemporaryDirectory(prefix='jarvis-native-fixture-') as directory:
        exe=Path(directory)/name
        shutil.copyfile('/bin/bash',exe);exe.chmod(0o700)
        rc=subprocess.run([str(exe),'--noprofile','--norc','-c','exit 37'],cwd=root,timeout=10).returncode
        if rc!=37: raise RuntimeError('fixture exit mismatch')


def check(db,win_source,wsl_source,win_name,wsl_name):
    query="""SELECT a.source, CAST(f.bytes AS TEXT) FROM artifact a JOIN part f
    ON a.scope=f.scope AND a.id=f.artifact AND f.key='fields'
    WHERE a.representation='process.events' AND a.origin='observed'
    AND ((a.source=? AND json_extract(CAST(f.bytes AS TEXT),'$.executable')=?)
      OR (a.source=? AND json_extract(CAST(f.bytes AS TEXT),'$.executable')=?))"""
    deadline=time.monotonic()+100
    counts=(0,0)
    while time.monotonic()<deadline:
        try:
            with closing(sqlite3.connect(db.resolve().as_uri()+'?mode=ro',uri=True,timeout=2)) as conn:
                rows=conn.execute(query,(win_source,win_name,wsl_source,wsl_name)).fetchall()
            w=[json.loads(r[1]) for r in rows if r[0]==win_source]
            l=[json.loads(r[1]) for r in rows if r[0]==wsl_source]
            counts=(len(w),len(l))
            def operation(records,op): return [r for r in records if r.get('operation')==op]
            a,b,c=(operation(w,x) for x in ('start','terminate','exit_status'))
            d,e=(operation(l,x) for x in ('start','terminate'))
            if len(w)==3 and len(l)==2 and all(len(x)==1 for x in (a,b,c,d,e)):
                if (a[0]['execution']==b[0]['execution'] and a[0]['pid']==b[0]['pid']==c[0]['pid']
                    and a[0]['image']==b[0]['image']==c[0]['image'] and c[0]['exit_code']==37
                    and d[0]['execution']==e[0]['execution'] and e[0]['exit_code']==37
                    and all('arguments' not in r and 'command_line' not in r for r in w+l)):
                    print('PASS installed Journal: Windows start/terminate/exit 37; WSL start/exit 37; exact unique originals',flush=True)
                    return
                raise RuntimeError('fixture identity or status mismatch')
            if len(w)>3 or len(l)>2: raise RuntimeError('unexpected fixture duplicates')
        except sqlite3.OperationalError:
            pass
        time.sleep(1)
    print(f'Fixture originals: Windows {counts[0]}/3; WSL {counts[1]}/2',flush=True)
    raise RuntimeError('installed native delivery not yet verified')

if __name__=='__main__':
    ap=argparse.ArgumentParser();sub=ap.add_subparsers(dest='action',required=True)
    g=sub.add_parser('guest');g.add_argument('root');g.add_argument('name')
    c=sub.add_parser('check');c.add_argument('db',type=Path);c.add_argument('win_source');c.add_argument('wsl_source');c.add_argument('win_name');c.add_argument('wsl_name')
    a=ap.parse_args()
    try:
        if a.action=='guest':
            if not re.fullmatch(r'jarvis-fixture-[a-f0-9]{32}',a.name): raise ValueError('fixture name')
            guest_fixture(a.root,a.name)
        else: check(a.db,a.win_source,a.wsl_source,a.win_name,a.wsl_name)
    except Exception as exc:
        print('Native process verification failed: '+type(exc).__name__,flush=True)
        raise SystemExit(1)
