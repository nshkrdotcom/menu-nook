"""Pure configuration and authority checks; real sensors are qualified on the owner host."""
import hashlib
import importlib.util
import json
from pathlib import Path
import re
import tempfile
import unittest
import xml.etree.ElementTree as ET


def load(name):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(name + '.py'))
    module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
    return module

p = load('production')
g = load('guest_service')


def sources():
    return [{'kind':'windows-processes','id':'a'*32,'binding':'b'*32,'target':{'environment':'windows','account':r'TEST\Owner','sid':'S-1-5-21-1-2-3-1001','project_root':r'C:\projects'}},
            *[{'kind':'ubuntu-processes','id':c*32,'binding':'b'*32,'target':{'environment':'wsl','distribution':'ubuntu26-dev','uid':1000,'root':root}}
              for c,root in [('c','/home/home/p/g/n'),('d','/home/home/p/g/g')]]]


class ProductionTests(unittest.TestCase):
    def config(self):
        s = sources()
        return p.make_config(s,{x['id']:'f'*64 for x in s},r'C:\spool',r'C:\queue','2026-12-18T01:00:00.000Z')

    def test_windows_queries_are_account_cutoff_scoped(self):
        cfg = self.config()
        for k,field,identity in [('sysmon','User',r'TEST\Owner'),('exit','SubjectUserSid','S-1-5-21-1-2-3-1001')]:
            rec = cfg['receivers']['windows_event_log/'+k]
            query = ET.fromstring(rec['query']).find('Query/Select').text
            self.assertIn(f"Data[@Name='{field}']='{identity}'",query)
            self.assertIn("TimeCreated[@SystemTime >= '2026-12-18T01:00:00.000Z']",query)
            self.assertNotIn('channel',rec); self.assertTrue(rec['raw'])
            self.assertEqual(rec['max_reads'],32)
            self.assertEqual(rec['poll_interval'],'250ms')
            self.assertEqual(rec['storage'],'file_storage')

    def test_private_persistent_loopback_per_source(self):
        cfg = self.config()
        self.assertEqual(set(cfg['extensions']),{'file_storage'})
        for s in sources():
            e=cfg['exporters']['otlp_http/'+s['id']]
            self.assertEqual(e['logs_endpoint'],f"http://127.0.0.1:47291/jarvis/otlp/{s['id']}/v1/logs")
            self.assertEqual(e['sending_queue']['batch']['max_size'],1)
            self.assertEqual(e['sending_queue']['storage'],'file_storage')
            self.assertEqual(e['retry_on_failure']['max_elapsed_time'],'0s')
        self.assertTrue(cfg['extensions']['file_storage']['fsync'])

    def test_wsl_namespace_path_and_integer_parse(self):
        for separator in ('/','\\'):
            path = separator.join(['C:','spool','01234567-0123-0123-0123-0123456789ab_4026531836_4026531840','events-2026-12-18T01-00-00.jsonl'])
            match = re.search(p.PATH_PATTERN,path)
            self.assertEqual(match.group('pid'),'4026531836'); self.assertEqual(match.group('mnt'),'4026531840')
        self.assertIsNone(re.search(p.PATH_PATTERN,'C:/spool/no-identity/events.jsonl'))
        cfg=self.config(); self.assertTrue(cfg['receivers']['filelog/tetragon']['operators'][-1]['parse_ints'])
        self.assertEqual(len([k for k in cfg['processors'] if k.startswith('filter/')]),2)

    def test_reject_mixed_or_overlapping_sources(self):
        for key,value in [('uid',0),('distribution','other'),('root','/home/home/p/g/n/child'),('root','/home/home/p/../private')]:
            s=sources(); s[2]['target'][key]=value
            with self.assertRaises(ValueError): p.select_sources(s)
        s=sources(); s[0]['target']['account']="BAD\\x' or 'x'='x"
        with self.assertRaises(ValueError): p.select_sources(s)

    def test_guest_policy_keeps_native_identity_and_excludes_arguments(self):
        filters,masks=g.scope_filters(1000,['/home/home/p/g/n'],401,402)
        for line in filters.splitlines():
            exp=json.loads(line)['cel_expression'][0]
            for field in ('.uid == 1000u','.ns.pid.inum == 401u','.ns.mnt.inum == 402u','.cwd.startsWith("/home/home/p/g/n/")'):
                self.assertIn(field,exp)
        for line in masks.splitlines():
            fields=json.loads(line)['fields']; self.assertNotIn('arguments',fields); self.assertNotIn('environment',fields)
            self.assertIn('process.exec_id',fields); self.assertIn('process.ns.pid.inum',fields)
        self.assertIn('status,signal',masks)

    def test_guest_fail_closed_on_pause_profile_drift_and_invalid_epoch(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp); profile=root/'profile.json'; profile.write_text('{}')
            epoch=root/'guest-collection.epoch'; epoch.write_text('a'*32)
            plan={'profile':str(profile),'profile_sha256':hashlib.sha256(profile.read_bytes()).hexdigest()}
            self.assertEqual(g.allowed(plan),'a'*32)
            pause=root/'guest-collection.paused'; pause.touch(); self.assertIsNone(g.allowed(plan)); pause.unlink()
            epoch.write_text('bad'); self.assertIsNone(g.allowed(plan)); epoch.write_text('b'*32)
            profile.write_text('{"changed":true}'); self.assertIsNone(g.allowed(plan))

    def test_argument_transform_removes_standard_xml_fields(self):
        st=self.config()['processors']['transform/windows_arguments']['log_statements'][0]
        pattern=json.JSONDecoder().raw_decode(st.split('log.body, ',1)[1])[0]
        raw='<Data Name="CommandLine">secret &amp; value</Data><Data Name=\'ParentCommandLine\'>other</Data><Data Name="Image">git.exe</Data>'
        self.assertEqual(re.sub(pattern,'',raw),'<Data Name="Image">git.exe</Data>')

if __name__=='__main__': unittest.main()
