"""Run with either Python 2.7 or Python 3. Does not need Docker or a database."""
from __future__ import print_function

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import zlib

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'scripts'))
import dbctl as db

MYSQL = b'-- MySQL dump\n-- Server version 8.0.36\nSELECT 1;\n-- Dump completed on 2026-01-01\n'
PG = b'-- PostgreSQL database dump\nSELECT 1;\n-- PostgreSQL database dump complete\n--\n\\unrestrict x\n'
CONFIG = b' DB_HOST=old\r\nDB_HOST=external\r\nDB_NAME=db\nDB_USER=app\nDB_PASSWORD= hidden =#$" \n'


def gzip(data):
    obj = zlib.compressobj(6, zlib.DEFLATED, 31)
    return obj.compress(data) + obj.flush()


class TestDBCTL(unittest.TestCase):
    def setUp(self):
        self.addCleanup(os.umask, os.umask(0o077))
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp)
        for key in ('EXTERNAL', 'LOCK', 'PENDING'):
            self.addCleanup(setattr, db, key, getattr(db, key))
        db.EXTERNAL = self.path('adapters')
        db.LOCK, db.PENDING = self.path('run/lock'), self.path('state/pending')
        old = os.environ.copy()
        self.addCleanup(os.environ.update, old)
        self.addCleanup(os.environ.clear)
        for key in ('DBCTL_RESTORE_ID', 'DBCTL_LOCK_FD'):
            os.environ.pop(key, None)
        os.environ['PATH'] = self.tmp + ':' + old['PATH']
        self.config = self.file('config.txt', CONFIG)

    def path(self, name):
        return os.path.join(self.tmp, name)

    def file(self, name, data):
        with open(self.path(name), 'wb') as f:
            f.write(data)
        return self.path(name)

    def test_legacy_config(self):
        path = self.file('config.txt', CONFIG + b'DB_HOST=::1\nDB_USE_SSL=Yes\nREDIS_HOST=old\n REDIS_HOST=redis\r\n')
        cfg = db.config(path, 'backup', 'mariadb@[::1]:3306/db')
        self.assertEqual(set(cfg['targets']), set(['mysql@[::1]:3306/db', 'mariadb@[::1]:3306/db']))
        self.assertTrue(cfg['builtin_redis'])
        self.assertEqual(cfg['password'], b' hidden =#$" ')
        self.assertTrue(cfg['tls'])
        scoped = self.file('scoped', CONFIG + b'DB_HOST=fe80::1%eth0')
        self.assertEqual(db.config(scoped)['host'], 'fe80::1%eth0')
        self.assertRaises(db.Error, db.config, path, 'restore', 'mysql@[::1]:3307/db')
        for field in (b'DB_ENGINE=../mysql', b'DB_HOST=postgresql', b'DB_NAME=x=y', b'DB_NAME=../test',
                      b'DB_PORT=0', b'DB_PORT=65536', b'DB_USE_SSL=maybe'):
            self.assertRaises(db.Error, db.config, self.file('bad', CONFIG + field))

    def test_full_backups(self):
        old = MYSQL.replace(b'MySQL dump', b'MariaDB dump 10.19 Distrib 10.6-MariaDB')
        for fmt, data in (
                ('mysql_sql', old), ('mysql_sql', old.replace(b'8.0.36', b'5.7.44-log')),
                ('mysql_sql', old.replace(b'8.0.36', b'8.0.36-0ubuntu0.22.04.1')),
                ('mysql_sql', old.replace(b'8.0.36', b'5.7.44-0ubuntu0.18.04.1-log')),
                ('mysql_sql', old.replace(b'8.0.36', b'8.0.41-1debian12')),
                ('mariadb_sql', old.replace(b'8.0.36', b'5.5.5-10.6.28-MariaDB')),
                ('mysql_sql', b'\xef\xbb\xbf# comment\n' + MYSQL),
                ('mysql_sql', MYSQL.replace(b'SELECT', b'INSERT ' + b'x' * 500000 + b';\nSELECT')),
                ('postgres_custom', b'PGDMP\x01' + b'x' * 600000),
                ('postgres_sql', PG.replace(b'SELECT 1;', b'COPY t (v) FROM stdin;\nUSE other;\n\\.'))):
            for stored in (data, gzip(data)):
                info = db.verify(self.file('legacy', stored))
                self.assertEqual(info['format'], fmt)
                self.assertEqual(info['sha256'], hashlib.sha256(stored).hexdigest())
                self.assertEqual(info['size'], len(stored))
                self.assertEqual(info['requires_reset_public'], fmt == 'postgres_custom')

    def test_reject_bad_dumps(self):
        gz = gzip(MYSQL)
        for data in (b'', b'PGDMP', b'SELECT 1', b'-- MySQL dump\n', MYSQL + MYSQL, PG + PG,
                     gz + gz, gz[:-5] + b'\x00' * 5, PG.replace(b'SELECT', b'\\connect other\nSELECT')):
            self.assertRaises((db.Error, zlib.error), db.verify, self.file('bad', data))
        for i in range(1, 9):
            self.assertRaises((db.Error, zlib.error), db.verify, self.file('bad', gz[:-i]))
        for cmd in (b'USE other;', b'CREATE DATABASE other;', b'drop DATABASE other;', b'\\c other'):
            data = MYSQL.replace(b'SELECT 1;', b'x' * (2 * db.BLOCK - MYSQL.index(b'SELECT') - 2) + b'\n' + cmd)
            self.assertRaises(db.Error, db.verify, self.file('bad', data))
        for name in ('db-no_audit-v4.10.1-2026-12-20_15:20:12.sql', 'audits_v4_2026-12-20_152012.sql.gz',
                     'db-audit-v4-2026-12-20_152012.sql.gz'):
            self.assertRaises(db.Error, db.verify, self.file(name, MYSQL))
        os.symlink(self.file('full.sql', MYSQL), self.path('link'))
        self.assertRaises(db.Error, db.verify, self.path('link'))

    def test_builtin_volume(self):
        cfg = dict(volume=self.tmp, host='mysql', packages=db.adapters('mysql'))
        data = self.path('mariadb/data')
        os.makedirs(os.path.join(data, 'mysql'))
        os.makedirs(self.path('mysql/data'))
        mount = dict(Destination='/var/lib/mysql', Type='bind', Source=data)
        self.addCleanup(setattr, db, 'docker', db.docker)
        db.docker = lambda *args: 'id true jms mysql ' + json.dumps([mount])
        self.assertEqual(db.builtin_id(cfg, 'mariadb', '10.6'), 'id')
        self.file('mysql/data/.other', b'')
        self.assertRaises(db.Error, db.builtin_id, cfg, 'mariadb', '10.6')
        os.unlink(self.path('mysql/data/.other'))
        mount['Source'] = self.path('mysql/data')
        self.assertRaises(db.Error, db.builtin_id, cfg, 'mariadb', '10.6')

    def test_lock_and_pending(self):
        os.mkdir(self.path('run'))
        os.chmod(self.path('run'), 0o775)
        self.assertRaises(db.Error, db.private_dir, self.path('run'))
        os.chmod(self.path('run'), 0o755)
        with db.reserve('backup'):
            with self.assertRaises(db.Error):
                with db.reserve('restore'):
                    self.fail('conflicting restore')
        pending = self.file('state/pending', b'{"task_id":"my-task","phase":"importing"}')
        os.chmod(pending, 0o600)
        with open(db.LOCK, 'rb+') as owner:
            db.fcntl.flock(owner, db.fcntl.LOCK_EX)
            os.environ['DBCTL_LOCK_FD'] = str(owner.fileno())
            for task, action in [('other', 'restore'), ('my-task', 'backup')]:
                os.environ['DBCTL_RESTORE_ID'] = task
                with self.assertRaises(db.Error):
                    with db.reserve(action):
                        self.fail('ignored pending marker')
            with db.reserve('restore') as state:
                self.assertEqual(state['task_id'], 'my-task')
            self.file('state/pending', b'{"task_id":"my-task","phase":"imported"}')
            with self.assertRaises(db.Error):
                with db.reserve('restore'):
                    self.fail('repeated import')
            os.unlink(pending)
            del os.environ['DBCTL_LOCK_FD']
            with self.assertRaises(db.Error):
                with db.reserve('backup'):
                    self.fail('released parent lock')
        os.environ['DBCTL_LOCK_FD'] = '1'
        with self.assertRaises(db.Error):
            with db.reserve('backup'):
                self.fail('wrong descriptor')

    def test_restore_passes(self):
        self.addCleanup(setattr, db, 'WRITE_STATE', db.WRITE_STATE)
        calls, passes = [], []
        chunks = db.chunks

        def counted(*args):
            passes.append(0)
            for block in chunks(*args):
                passes[-1] += len(block)
                yield block
        self.addCleanup(setattr, db, 'chunks', chunks)
        db.chunks = counted

        class Client(object):
            info = dict(product='mysql')
            adapter = dict(formats=['mysql_sql'])

            def run(self, action, source, **env):
                calls.append((action, b''.join(source)))

        client = Client()
        data = MYSQL.replace(b'SELECT', b'-- test\n' * 30000 + b'SELECT')
        path = self.file('db.sql.gz', gzip(data))
        verified = db.verify(path, client)
        opts = argparse.Namespace(sha256=verified['sha256'], instance='test')
        db.verify(path, client, opts, verified)
        self.assertEqual(passes, [len(data)] * 2)
        self.assertEqual(calls, [('verify', data[:db.BLOCK]), ('restore', data)])
        # Even with the digest, standalone restore must do its own preflight.
        db.verify(path, client, opts)
        self.assertEqual(calls[:2], calls[2:])
        self.assertEqual(passes, [len(data)] * 4)
        # A different inode with identical bytes is not the verified file.
        os.rename(self.file('substitute', db.read(path)), path)
        self.assertRaises(db.Error, db.verify, path, client, opts, verified)
        self.assertEqual(len(passes), 4)
        verified = db.verify(path, client)
        os.utime(path, (1000, 1000))
        self.assertRaises(db.Error, db.verify, path, client, opts, verified)
        self.assertEqual(len(passes), 5)

    def test_adapter_permissions(self):
        source = os.path.join(db.ROOT, 'adapters')
        self.addCleanup(setattr, db, 'ROOT', db.ROOT)
        db.ROOT = self.path('installer')
        for root, product, dir_mode, file_mode in (
                (os.path.join(db.ROOT, 'adapters'), 'postgresql', 0o775, 0o664),
                (db.EXTERNAL, 'vastbase', 0o777, 0o666)):
            directory = os.path.join(root, product)
            shutil.copytree(os.path.join(source, product), directory)
            for path in (root, directory, os.path.join(directory, 'adapter.json'), os.path.join(directory, 'adapter.sh')):
                os.chmod(path, dir_mode if os.path.isdir(path) else file_mode)
                if os.geteuid() == 0:
                    os.chown(path, 12345, -1)
            self.assertEqual(db.adapters(product)[0]['product'], product)

    def test_adapter_validation_and_caps(self):
        os.makedirs(self.path('adapters/demo'), 0o700)
        script = self.file('adapters/demo/adapter.sh', b'exit 0\n')
        valid = (b'{"api_version":1,"product":"demo","engine":"demo","description":"Demo","default_port":8848,'
                 b'"images":["vendor/db:1.2"],"capabilities":["check"]}')
        self.file('adapters/demo/adapter.json', valid)
        self.file('config.txt', CONFIG + b'DB_ENGINE=demo\n')
        self.assertEqual(db.config(self.config)['port'], '8848')
        self.assertRaises(db.Error, db.config, self.config, 'backup')
        for key, replacement in [(b'1,', b'1,"api_version":1,'), (b'1.2', b'latest'),
                                 (b'"check"', b'"check","backup"'), (b'8848', b'65536')]:
            self.file('adapters/demo/adapter.json', valid.replace(key, replacement))
            self.assertRaises(db.Error, db.adapters, 'demo')
        self.file('adapters/demo/adapter.json', valid)
        os.rename(script, script + '.real')
        os.symlink(script + '.real', script)
        self.assertRaises(db.Error, db.adapters, 'demo')
        bundled = db.adapters('mysql')
        os.symlink(self.path('adapters/demo'), self.path('adapters/mysql'))
        self.assertEqual(db.adapters('mysql'), bundled)

    def test_cli(self):
        stub = self.file('docker', b'''#!/bin/sh
set -eu
case "$1" in image) echo "$REF sha256:test"; exit;; run) ;; *) exit 2;; esac
case "$*" in *hidden*) exit 3;; *--pull=never*) ;; *) exit 4;; esac
case "$*" in
 *"adapter.sh check") echo "$PROBE";;
 *"adapter.sh backup") cat payload;;
 *"adapter.sh verify")
    case "$*" in *password*|*ca.pem*|*DB_HOST=*) exit 1;; *"--network none"*) cat >verified;; *) exit 2;; esac;;
 *"adapter.sh restore") cat >written; echo import >>calls; echo hidden >&2; exit "$FAIL";;
 *) exit 2;;
esac
''')
        os.chmod(stub, 0o700)

        def cli(action, *args, **options):
            code = ('import sys;sys.path.insert(0,sys.argv.pop(1));import dbctl as d;'
                    'd.LOCK="run/lock";d.PENDING="state/pending";d.EXTERNAL="adapters";sys.exit(d.main())')
            proc = subprocess.Popen([sys.executable, '-ESB', '-c', code, os.path.dirname(db.__file__),
                                     action, '--json', '--config', self.config] + list(args),
                                    cwd=self.tmp, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            out, err = proc.communicate()
            self.assertNotIn(b'hidden', err + out)
            self.assertEqual(proc.returncode, options.get('status', 0), (out, err))
            return json.loads((err if proc.returncode else out).decode())

        probe = dict(product='mysql', version='8.0.36', database='db', instance_id='id', tls=False)
        os.environ.update(PROBE=json.dumps(probe), REF='other:8.0', FAIL='1')
        self.assertEqual(cli('check', status=1)['code'], 'missing_client')
        os.environ['REF'] = 'mysql:8.0'
        self.file('config.txt', CONFIG + b'DB_USE_SSL=on')
        self.assertEqual(cli('check', status=1)['code'], 'tls')
        self.file('config.txt', CONFIG)
        self.file('payload', b'')
        cli('backup', '--output-dir', self.tmp, status=1)
        self.assertFalse(any(n.startswith('.dbctl-') or n.endswith('.gz') for n in os.listdir(self.tmp)))
        payload = MYSQL.replace(b'SELECT', b'\n' * 200000 + b'SELECT')
        self.file('payload', payload)
        result = cli('backup', '--output-dir', self.tmp)
        self.assertEqual(len(db.read(self.path('verified'))), db.BLOCK)
        args = ['--file', result['path'], '--confirm-target', result['database']['target']]
        for key in ('--sha256', '--instance'):
            self.assertEqual(cli('restore', *(args + [key, 'wrong']), **{'status': 1})['write_state'], 'not_started')
        self.assertEqual(cli('restore', *args, **{'status': 2})['write_state'], 'started')
        self.assertEqual(db.read(self.path('calls')), b'import\n')
        self.assertEqual(db.read(self.path('written')), payload)
        name = u'\u4e1a\u52a1\u5e93'
        self.file('config.txt', CONFIG + b'CURRENT_VERSION=release/5.3\nDB_NAME=' + name.encode('utf-8') +
                  b'\r\nREDIS_HOST=redis\r\n')
        os.environ.update(PROBE=json.dumps(dict(probe, database=name)), FAIL='0')
        target = (u'mysql@external:3306/' + name).encode('utf-8')
        cfg = cli('check', '--offline', '--require', 'restore', '--confirm-target', target)
        self.assertTrue(cfg['builtin_redis'])
        instance = cli('check')['instance_id'].encode('utf-8')
        self.assertEqual(cli('backup', '--output-dir', self.tmp, status=1)['code'], 'config')
        result = cli('restore', '--file', result['path'], '--confirm-target', target, '--instance', instance)
        self.assertEqual(result['write_state'], 'imported')
        os.makedirs(self.path('adapters/demo'), 0o700)
        self.file('adapters/demo/adapter.sh', b'exit 0\n')
        self.file('adapters/demo/adapter.json', b'{"api_version":1,"product":"demo","engine":"demo",'
                  b'"default_port":8848,"images":["vendor/db:1"],"formats":["vendor_native"],'
                  b'"capabilities":["check","backup","restore","verify"]}')
        self.file('config.txt', CONFIG + b'DB_ENGINE=demo')
        os.environ.update(PROBE=json.dumps(dict(probe, product='demo')), REF='vendor/db:1', FAIL='0')
        payload = b'\0native dump' * 50000
        self.file('payload', payload)
        result = cli('backup', '--output-dir', self.tmp)
        path = result['path']
        self.assertEqual(db.read(self.path('verified')), payload)
        self.assertEqual(db.verify(path)['sha256'], result['sha256'])
        self.assertEqual(cli('restore', '--file', path, '--confirm-target', 'demo@external:8848/db')['write_state'], 'imported')
        self.assertEqual(db.read(self.path('written')), payload)
        raw = bytearray(db.read(path))
        raw[-1] ^= 1
        self.file(path, raw)
        self.assertRaises(db.Error, db.verify, path)


if __name__ == '__main__':
    unittest.main()
