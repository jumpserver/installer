"""Opt-in Docker test. Only use cached images, isolated networks and disposable volumes."""
from __future__ import print_function

import fcntl
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
import uuid

join = os.path.join
scripts = os.path.abspath(join(os.path.dirname(__file__), '..', 'scripts'))
docker = subprocess.check_output(['which', 'docker']).decode().strip()


class RoundTrip(unittest.TestCase):
    def exercise(self, product, image, tmp):
        pg = product == 'postgresql'
        engine = 'postgresql' if pg else 'mysql'
        dest = '/var/lib/postgresql/data' if pg else '/var/lib/mysql'
        name = 'dbctl-test-' + uuid.uuid4().hex[:12]
        user, password = 'jumpserver', 'db#=: $' + uuid.uuid4().hex
        data = join(tmp, product, 'data')
        os.makedirs(data)
        env = dict(os.environ, PATH=tmp + ':' + os.environ['PATH'], REAL_DOCKER=docker, TEST_ID=name,
                   MYSQL_PASSWORD=password, MYSQL_PWD=password, PGPASSWORD=password, POSTGRES_PASSWORD=password)
        # Redirect fixed deployment names only in the child process.
        with open(join(tmp, 'docker'), 'w') as f:
            f.write('''#!/bin/bash
set -eu
args=()
for arg in "$@"; do
  case "$arg" in jms_net|jms_mysql|jms_postgresql) arg="$TEST_ID";; esac
  args+=("$arg")
done
exec "$REAL_DOCKER" "${args[@]}"
''')
        os.chmod(join(tmp, 'docker'), 0o700)

        def run(*args):
            return subprocess.check_output([docker] + list(args), env=env, stderr=subprocess.PIPE)

        def sql(query):
            if pg:
                return run('exec', '-e', 'PGPASSWORD', name, 'psql', '-h127.0.0.1', '-U', user, '-Atc', query).strip()
            return run('exec', '-e', 'MYSQL_PWD', name, 'mysql', '-h127.0.0.1', '-u' + user, '-N', user, '-e', query).strip()

        def cli(action, *args, **options):
            code = ('import sys;sys.path.insert(0,sys.argv.pop(1));import dbctl;'
                    'dbctl.LOCK="run/dbctl.lock";dbctl.PENDING="state/pending";sys.exit(dbctl.main())')
            child, extra = env, {}
            if 'lock' in options:
                fd = options['lock'].fileno()
                child = dict(env, DBCTL_LOCK_FD=str(fd), DBCTL_RESTORE_ID=name)
                if sys.version_info[0] >= 3:
                    extra['pass_fds'] = (fd,)
            proc = subprocess.Popen([sys.executable, '-ESB', '-c', code, scripts, action, '--json',
                                     '--config', 'config.txt'] + list(args), env=child, cwd=tmp,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, **extra)
            out, err = proc.communicate()
            self.assertEqual(proc.returncode, options.get('status', 0), (action, err))
            return json.loads((err if proc.returncode else out).decode())

        args = ['run', '--pull=never', '-d', '--name', name, '--network', name, '--network-alias', engine,
                '--network-alias', 'external-db', '--label', 'com.docker.compose.project=jms',
                '--label', 'com.docker.compose.service=' + engine, '-v', data + ':' + dest]
        if pg:
            args += ['-e', 'PGDATA=' + dest, '-e', 'POSTGRES_PASSWORD', '-e', 'POSTGRES_USER=' + user]
        else:
            args += ['-e', 'MYSQL_RANDOM_ROOT_PASSWORD=yes', '-e', 'MYSQL_DATABASE=' + user,
                     '-e', 'MYSQL_USER=' + user, '-e', 'MYSQL_PASSWORD']
        if product == 'mysql':
            args.append(image)
        else:
            certs = join(tmp, 'certs')
            os.mkdir(certs)
            subprocess.check_output(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
                                     '-subj', '/CN=external-db', '-days', '1', '-keyout', 'server.key',
                                     '-out', 'db_ca.pem'], cwd=certs, stderr=subprocess.PIPE)
            server = ('postgres -c ssl=on -c ssl_key_file=/server.key -c ssl_cert_file=/server.crt' if pg else
                      'mariadbd --ssl-key=/server.key --ssl-cert=/server.crt')
            args += ['-v', certs + ':/certs:ro', '--entrypoint', '/bin/bash', image, '-ec',
                     'install -o %s -m 600 /certs/server.key /server.key\ninstall -m 644 /certs/db_ca.pem /server.crt\n'
                     'exec docker-entrypoint.sh %s' % ('postgres' if pg else 'mysql', server)]
        run('network', 'create', '--internal', name)
        self.addCleanup(run, 'network', 'rm', name)
        run(*args)
        self.addCleanup(run, 'rm', '-fv', name)
        for attempt in range(70):
            try:
                if sql('select 1') == b'1':
                    break
            except subprocess.CalledProcessError:
                pass
            time.sleep(1)
        else:
            self.fail('database did not start')
        sql('CREATE TABLE round_trip(v INT); INSERT INTO round_trip VALUES(42)')
        for host in (engine, 'external-db'):
            external = host != engine
            print('Testing', image, host)
            hint = image
            if external:
                hint = 'postgres:18.7-trixie' if pg else ('mariadb:10.6' if image == 'mysql:8.0' else 'mysql:8.0')
            with open(join(tmp, 'config.txt'), 'w') as f:
                f.write('VOLUME_DIR=%s\nDB_ENGINE=%s\nDB_IMAGE=%s\nDB_USER=%s\nDB_HOST=%s\nDB_NAME=%s\n'
                        'DB_PASSWORD=%s\nCURRENT_VERSION=v4.10.1\nDB_USE_SSL=%d\n' %
                        (tmp, engine, hint, user, host, user, password, external))
            dump = cli('backup', '--output-dir', tmp, '--compression', 'none' if external else 'gzip')
            db = dump['database']
            self.assertEqual((db['product'], db['tls'], db['builtin']), (product, external, not external))
            options = ['--confirm-target', db['target'], '--instance', db['instance_id']]
            if pg:
                options.append('--reset-public')

            def restore(path):
                sql('UPDATE round_trip SET v=0')
                pending = join(tmp, 'state/pending')
                with open(join(tmp, 'run/dbctl.lock'), 'r+b') as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    info = cli('verify', '--file', path)
                    file_id = info.pop('file_id')
                    if path == dump['path']:
                        self.assertEqual(info, dict((k, v) for k, v in dump.items() if k != 'path'))
                    self.assertEqual(info['product'], product)
                    with open(pending, 'w') as marker:
                        os.fchmod(marker.fileno(), 0o600)
                        json.dump(dict(task_id=name, phase='importing', file_id=file_id, sha256=info['sha256']), marker)
                    result = cli('restore', '--file', path, '--sha256', info['sha256'], *options, **{'lock': lock})
                    os.unlink(pending)
                self.assertEqual(result['write_state'], 'imported')
                self.assertEqual(sql('SELECT v FROM round_trip'), b'42')

            path = join(tmp, 'legacy.sql')
            if pg and not external:
                with open(path, 'wb') as f:
                    f.write(b'PGDMP\x01' + b'\0' * 256)
                # The real import detects invalid custom data and rolls back the schema reset.
                self.assertEqual(cli('restore', '--file', path, *options, **{'status': 2})['write_state'], 'started')
                self.assertEqual(sql('SELECT v FROM round_trip'), b'42')
            restore(dump['path'])
            if external and product != 'mariadb':
                if pg:
                    legacy = run('exec', '-e', 'PGPASSWORD', name, 'pg_dump', '-h127.0.0.1', '-U', user,
                                 '--clean', '--if-exists', '--no-owner', user)
                else:
                    # Older installers used MariaDB mysqldump for external MySQL.
                    legacy = run('run', '--rm', '--pull=never', '--network', name, '-e', 'MYSQL_PWD',
                                 'mariadb:10.6', 'mysqldump', '--skip-add-locks', '--single-transaction',
                                 '-h' + host, '-u' + user, user)
                with open(path, 'wb') as f:
                    f.write(legacy)
                restore(path)
            if external and pg:
                sql('CREATE SCHEMA already_exists')
                conflict = cli('backup', '--output-dir', join(tmp, 'conflict'))
                sql('UPDATE round_trip SET v=17')
                result = cli('restore', '--file', conflict['path'], *options, **{'status': 2})
                self.assertEqual(result['write_state'], 'started')
                self.assertEqual(sql('SELECT v FROM round_trip'), b'17')


def case(product, image):
    def test(self):
        tmp = tempfile.mkdtemp(prefix='dbctl-test-')
        self.addCleanup(shutil.rmtree, tmp)
        self.exercise(product, image, tmp)
    return test


for db, tag in [('mysql', 'mysql:8.0'), ('mariadb', 'mariadb:10.6'), ('mysql', 'mysql:5.7-debian'),
                ('postgresql', 'postgres:16.15-bookworm'), ('postgresql', 'postgres:18.7-trixie')]:
    setattr(RoundTrip, 'test_' + tag.split('-')[0].replace(':', '_').replace('.', '_'), case(db, tag))

if __name__ == '__main__':
    unittest.main(verbosity=2)
