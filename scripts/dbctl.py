#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""One-shot database operations for installer and JDMC. Python 2.7 / 3, stdlib only."""
from __future__ import print_function

import argparse
import contextlib
import errno
import fcntl
import hashlib
import itertools
import json
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import uuid
import zlib

join = os.path.join
ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
EXTERNAL = '/etc/jumpserver/dbctl/adapters'
LOCK = '/run/jumpserver/dbctl.lock'
PENDING = '/var/lib/jumpserver/dbctl-restore.pending'
BUNDLED = {'mysql': ('mariadb', 'mysql'), 'postgresql': ('postgresql',)}
NATIVE = {'mysql_sql': ('mysql', '.sql'), 'mariadb_sql': ('mariadb', '.sql'),
          'postgres_sql': ('postgresql', '.sql'), 'postgres_custom': ('postgresql', '.dump')}
MAGIC = b'DBCTL1\n'
BLOCK = 65536
PARTIAL = re.compile(r'(?i)(?:(?:-audit-.*-|^audits_.*_)\d{4}-\d\d-\d\d_\d{6}\.sql'
                     r'|-no_audit-.*-\d{4}-\d\d-\d\d_\d\d:\d\d:\d\d\.(?:sql|dump))(?:\.gz)?$')
SWITCH_DB = re.compile(br'^[ \t]*(?:USE[ \t]+|(?:CREATE|DROP)[ \t]+DATABASE[ \t]+|\\(?:c|connect)[ \t]+)', re.I)
IMAGE = re.compile(r'^[a-z0-9][a-z0-9./:_-]*:[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\Z')
TEXT = type(u'')
WRITE_STATE = 'not_started'


class Error(Exception):
    def __init__(self, code, message):
        self.code = code
        Exception.__init__(self, message)


def require(ok, code, message):
    if not ok:
        raise Error(code, message)


def text(value):
    return value.decode('utf-8') if isinstance(value, bytes) else value


def encode(value):
    return value.encode('utf-8') if isinstance(value, TEXT) else value


def read(path):
    with open(path, 'rb') as f:
        return f.read()


def unique(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError('duplicate field')
    return result


def private_dir(path):
    try:
        os.makedirs(path, 0o700)
    except OSError as exc:
        if exc.errno != errno.EEXIST:
            raise
    st = os.lstat(path)
    require((st.st_mode & ~0o055) == (stat.S_IFDIR | 0o700) and st.st_uid == os.geteuid(),
            'lock', 'Untrusted maintenance directory')


@contextlib.contextmanager
def reserve(action):
    # Never unlock a shared file description held by jmsctl or JDMC.
    private_dir(os.path.dirname(LOCK))
    inherited = os.environ.get('DBCTL_LOCK_FD')
    if inherited:
        require(inherited.isdigit() and int(inherited) >= 3, 'lock', 'Invalid inherited lock')
        fd = os.dup(int(inherited))
    else:
        fd = os.open(LOCK, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    try:
        st = os.fstat(fd)
        require(st.st_mode == stat.S_IFREG | 0o600 and st.st_uid == os.geteuid() and
                st.st_nlink == 1 and os.path.samestat(st, os.lstat(LOCK)), 'lock', 'Invalid deployment lock')
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except IOError:
            raise Error('busy', 'Database maintenance in progress')
        private_dir(os.path.dirname(PENDING))
        pending = None
        owner = os.environ.get('DBCTL_RESTORE_ID', '')
        if os.path.lexists(PENDING):
            st = os.lstat(PENDING)
            require(action == 'restore' and inherited and re.match(r'^[A-Za-z0-9_-]+\Z', owner)
                    and st.st_mode == stat.S_IFREG | 0o600 and st.st_uid == os.geteuid()
                    and st.st_nlink == 1 and st.st_size <= BLOCK,
                    'pending', 'Unfinished database restore requires inspection')
            pending = json.loads(text(read(PENDING)), object_pairs_hook=unique)
            require(pending.get('task_id') == owner and pending.get('phase') == 'importing',
                    'pending', 'Restore task or phase changed')
        elif action == 'restore' and owner:
            raise Error('pending', 'Missing restore task')
        yield pending
    finally:
        os.close(fd)


def external(name):
    return (isinstance(name, (str, TEXT)) and re.match(r'^[a-z][a-z0-9_]{0,31}\Z', name)
            and not any(name in products for products in BUNDLED.values()))


def external_format(fmt):
    return fmt not in NATIVE and re.match(r'^[a-z][a-z0-9_]{0,63}\Z', fmt)


def trusted(path, directory=False):
    st = os.lstat(path)
    return (st.st_uid in (0, os.geteuid()) and not st.st_mode & 0o022 and
            (stat.S_ISDIR(st.st_mode) if directory else stat.S_ISREG(st.st_mode) and 0 < st.st_size <= 1 << 20))


def adapters(engine):
    bundled = engine in BUNDLED
    require(bundled or external(engine), 'config', 'Invalid DB_ENGINE')
    root = join(ROOT, 'adapters') if bundled else EXTERNAL
    result = []
    for product in BUNDLED.get(engine, (engine,)):
        directory = join(root, product)
        manifest, script = join(directory, 'adapter.json'), join(directory, 'adapter.sh')
        try:
            if not (trusted(root, True) and trusted(directory, True) and trusted(manifest) and trusted(script)):
                raise ValueError()
            a = json.loads(text(read(manifest)), object_pairs_hook=unique)
            caps = a['capabilities']
            fields = ['images', 'capabilities']
            if 'verify' in caps:
                fields.append('formats')
            for key in fields:
                items = a[key]
                if not (isinstance(items, list) and items and all(isinstance(v, TEXT) for v in items)):
                    raise ValueError()
            if (type(a['api_version']) is not int or a['api_version'] != 1
                    or a['product'] != product or a['engine'] != engine
                    or type(a['default_port']) is not int or not 0 < a['default_port'] < 65536
                    or (result and a['default_port'] != result[0]['default_port'])
                    or 'check' not in caps or set(caps) - set(('check', 'tls', 'backup', 'verify', 'restore'))
                    or (('backup' in caps or 'restore' in caps) and 'verify' not in caps)
                    or any(not IMAGE.match(i) or i.endswith(':latest') or '..' in i for i in a['images'])):
                raise ValueError()
            for fmt in a.get('formats', []):
                if not (NATIVE.get(fmt, (None,))[0] == product if bundled else external_format(fmt)):
                    raise ValueError()
            a['script'] = read(script)
            if not text(a['script']).strip() or b'\r' in a['script'] or b'\0' in a['script']:
                raise ValueError()
            result.append(a)
        except (ValueError, TypeError, KeyError, IOError, OSError):
            raise Error('adapter', 'Invalid or untrusted adapter for ' + product)
    return result


def config(path, required=None, confirmed=None):
    # Match installer get_config: last assignment wins; quotes, # and = are literal.
    values = {}
    for line in read(path).split(b'\n'):
        k, sep, v = line.rstrip(b'\r').lstrip(b' \t').partition(b'=')
        if sep and (k.startswith(b'DB_') or k in (b'REDIS_HOST', b'VOLUME_DIR', b'CURRENT_VERSION')):
            values[text(k)] = v if k == b'DB_PASSWORD' else text(v)
    engine = values.get('DB_ENGINE') or 'mysql'
    packages = adapters(engine)
    host, name, user = [values.get('DB_' + key, '') for key in ('HOST', 'NAME', 'USER')]
    volume = values.get('VOLUME_DIR', '')
    port = values.get('DB_PORT') or str(packages[0]['default_port'])
    builtin = host == engine and engine in BUNDLED
    require(host not in BUNDLED or builtin, 'config', 'DB_HOST conflicts with DB_ENGINE')
    require(re.match(r'^[\w.:%-]+\Z', host, re.UNICODE), 'config', 'Invalid DB_HOST')
    require(re.match(r'^[+]?[0-9]+\Z', port) and 0 < int(port) < 65536, 'config', 'Invalid DB_PORT')
    require(name and not name.startswith('-') and not re.search(r'[/\\=\t]', name) and user
            and not re.search(r'[\x00\r\n]', name + user + volume)
            and not re.search(br'[\x00\r\n]', values.get('DB_PASSWORD', b'')),
            'config', 'Invalid database configuration')
    require(not builtin or (os.path.isabs(volume) and os.path.normpath(volume).strip('/')),
            'config', 'Built-in database requires an absolute VOLUME_DIR')
    ssl = values.get('DB_USE_SSL', '').lower()
    require(ssl in ('', '0', 'false', 'off', 'no', '1', 'true', 'on', 'yes'), 'config', 'Invalid DB_USE_SSL')
    tls = ssl in ('1', 'true', 'on', 'yes')
    ca = join(os.path.dirname(path), 'certs/db_ca.pem')
    if not tls or not os.path.lexists(ca):
        ca = None
    elif not os.path.isfile(ca) or not os.path.getsize(ca):
        raise Error('tls', 'Invalid certs/db_ca.pem')
    caps = set(c for a in packages if not tls or 'tls' in a['capabilities'] for c in a['capabilities'])
    require(caps and (not required or required in caps), 'unsupported', 'Unsupported database operation or TLS')
    address = ('[%s]' % host if ':' in host else host) + ':' + str(int(port)) + '/' + name
    targets = [a['product'] + '@' + address for a in packages]
    if confirmed is not None:
        require(confirmed in targets, 'target', 'Confirm the exact database target')
    return dict(engine=engine, host=host, name=name, port=str(int(port)), user=user,
                password=values.get('DB_PASSWORD', b''), tls=tls, ca=ca, builtin=builtin,
                volume=volume, current=values.get('CURRENT_VERSION', ''), image=values.get('DB_IMAGE'), packages=packages,
                address=address, capabilities=sorted(caps), targets=targets,
                builtin_redis=values.get('REDIS_HOST') == 'redis')


def docker(*args):
    with open(os.devnull, 'wb') as null:
        try:
            return text(subprocess.check_output(['docker'] + list(args), stderr=null, close_fds=True)).strip()
        except (OSError, subprocess.CalledProcessError):
            raise Error('docker', 'Cannot inspect local Docker resources')


def clients(c):
    lines = docker('image', 'ls', '--no-trunc', '--format', '{{.Repository}}:{{.Tag}} {{.ID}}').splitlines()
    major = None
    if c['builtin'] and c['engine'] == 'postgresql':
        major = text(read(join(c['volume'], 'postgresql/data/PG_VERSION'))).strip()
    candidates = []
    for a in c['packages']:
        refs = a['images']
        repos = [ref.rsplit(':', 1)[0] for ref in refs] if c['engine'] in BUNDLED else []
        for line in lines:
            tag, _, image = line.partition(' ')
            if not image.startswith('sha256:'):
                continue
            match = re.match(r'^(.+):([0-9]+)(?:[.-][a-zA-Z0-9.-]+)?$', tag)
            if tag in refs:
                rank = refs.index(tag)
            elif match and match.group(1) in repos:
                rank = len(refs)  # Reuse local versioned tags from older installations.
            else:
                continue
            if (not major and tag == c['image']) or (major and match and match.group(2) == major):
                rank = -1
            candidates.append((rank, a, image))
    return sorted(candidates, key=lambda item: item[0])


def builtin_id(c, product, version):
    fmt = ('{{.Id}} {{.State.Running}} {{index .Config.Labels "com.docker.compose.project"}} '
           '{{index .Config.Labels "com.docker.compose.service"}} {{json .Mounts}}')
    fields = docker('inspect', '--type', 'container', '--format', fmt, 'jms_' + c['host']).split(' ', 4)
    require(len(fields) == 5 and fields[0] and fields[1:4] == ['true', 'jms', c['host']],
            'instance', 'Unexpected database container or owner')
    data = join(c['volume'], product, 'data')
    for a in c['packages']:
        if a['product'] != product:
            other = join(c['volume'], a['product'], 'data')
            require(not os.path.lexists(other) or (stat.S_ISDIR(os.lstat(other).st_mode) and not os.listdir(other)),
                    'instance', 'Ambiguous database volumes')
    dest = '/var/lib/mysql'
    if product == 'postgresql':
        dest = '/var/lib/postgresql/data'
        require(text(read(join(data, 'PG_VERSION'))).strip() == version.split('.')[0],
                'instance', 'PostgreSQL data directory version mismatch')
    require(os.path.isdir(data) and any(m['Destination'] == dest and m['Type'] == 'bind'
            and os.path.samefile(data, m['Source']) for m in json.loads(fields[4])),
            'instance', 'Database volume does not belong to this deployment')
    return fields[0]


class Client(object):
    def __init__(self, cfg, directory, opts):
        self.cfg, self.directory, self.opts = cfg, directory, opts
        self.info = {}
        self.save('password', cfg['password'])
        if cfg['ca']:
            self.save('ca.pem', read(cfg['ca']))

    def save(self, name, content):
        with open(join(self.directory, name), 'wb') as f:
            f.write(content)

    def run(self, action, source=None, sink=None, **env):
        name = 'dbctl-' + uuid.uuid4().hex
        offline = action == 'verify'
        args = ['docker', 'run', '--rm', '--pull=never', '--name', name, '--network',
                'none' if offline else 'jms_net', '-i', '--user', '0:0', '--cap-drop=ALL',
                '--security-opt=no-new-privileges']
        files = ['adapter.sh']
        if not offline:
            c = self.cfg
            files.append('password')
            if c['ca']:
                files.append('ca.pem')
            env.update(DB_HOST=c['host'], DB_USER=c['user'], DB_NAME=c['name'],
                       DB_PORT=c['port'], DB_USE_SSL=str(int(c['tls'])))
        for f in files:
            args.extend(['--mount', 'type=bind,source=%s,target=/run/dbctl/%s,readonly' %
                         (join(self.directory, f), f)])
        if self.info:
            env['DBCTL_TARGET_VERSION'] = self.info['version']
        for key, value in env.items():
            args.extend(['-e', key + '=' + value])
        args.extend(['--entrypoint', '/bin/sh', self.image, '/run/dbctl/adapter.sh', action])
        # Each action streams in one direction. Do not buffer a dump in memory
        # or forward arbitrary stderr containing credentials or SQL.
        with tempfile.TemporaryFile() as err, open(os.devnull, 'r+b') as null:
            proc = subprocess.Popen([encode(v) for v in args], close_fds=True, stderr=err,
                                    stdin=subprocess.PIPE if source else null,
                                    stdout=null if source else subprocess.PIPE)
            try:
                if source:
                    try:
                        for block in source:
                            proc.stdin.write(block)
                        proc.stdin.close()
                    except IOError as exc:
                        if exc.errno != errno.EPIPE or not proc.wait():
                            raise
                elif sink:
                    for block in iter(lambda: proc.stdout.read(BLOCK), b''):
                        sink(block)
                else:
                    reply = proc.stdout.read(4096)
                    require(len(reply) < 4096, 'probe', 'Invalid database identity')
                if proc.wait():
                    err.seek(0)
                    code = err.read(4096).strip()
                    allowed = (b'config unsupported connect auth tls product client_version format '
                               b'version target backup restore reset_required integrity').split()
                    raise Error(text(code) if code in allowed else 'client',
                                self.adapter['product'] + ' adapter ' + action + ' failed')
                if action == 'check':
                    return json.loads(text(reply), object_pairs_hook=unique)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
                    subprocess.call(['docker', 'rm', '-f', name], stdout=null, stderr=null, close_fds=True)
                if proc.stdout:
                    proc.stdout.close()
                if proc.stdin and not proc.stdin.closed:
                    try:
                        proc.stdin.close()
                    except IOError:
                        pass

    def connect(self, fmt=''):
        opts = self.opts
        signal.alarm(90)
        try:
            self.select_client(opts.action, fmt)
        finally:
            signal.alarm(0)
        if opts.action == 'restore':
            require(opts.confirm_target == self.info['target'] and
                    (not opts.instance or opts.instance == self.info['instance_id']),
                    'target', 'Actual database product or instance differs from confirmation')

    def select_client(self, action, fmt):
        c = self.cfg
        actual, seen = None, set()
        failure = Error('missing_client', 'Load a compatible local ' + c['engine'] + ' client image first')
        for _, a, image in clients(c):
            product = a['product']
            if image in seen or (actual and actual != product):
                continue
            seen.add(image)
            require(action in a['capabilities'] and (not c['tls'] or 'tls' in a['capabilities']),
                    'unsupported', 'Unsupported database operation or TLS')
            self.image, self.adapter = image, a
            self.save('adapter.sh', a['script'])
            try:
                got = self.run('check', DBCTL_ACTION=action, DBCTL_FORMAT=fmt)
            except Error as exc:
                if exc.code != 'client_version':
                    raise
                actual, failure = product, exc
                continue
            require(isinstance(got, dict) and all(isinstance(got.get(k), TEXT) and got[k]
                    and not re.search(r'[\0\r\n\t]', got[k]) for k in ('product', 'version', 'instance_id')),
                    'probe', 'Invalid database identity')
            require(got.get('database') == c['name'], 'target', 'Server selected a different database')
            require(got.get('tls') is c['tls'], 'tls', 'Server TLS state differs from DB_USE_SSL')
            if got['product'] != product:
                require(not actual and any(p['product'] == got['product'] for p in c['packages']),
                        'product', 'Unexpected database product')
                actual = got['product']
                failure = Error('missing_client', 'Load a local ' + actual + ' client image for this server')
                continue
            target = product + '@' + c['address']
            instance = (builtin_id(c, product, got['version']) if c['builtin']
                        else target + '@' + got['version'] + '/' + got['instance_id'])
            self.info = dict(engine=c['engine'], product=product, builtin=c['builtin'], tls=c['tls'],
                             target=target, version=got['version'], instance_id=instance)
            return
        raise failure


def chunks(f, prefix, length, compression, digest):
    """Bound memory even for very large INSERTs and highly compressible rows."""
    gz = zlib.decompressobj(31) if compression == 'gzip' else None
    while length > 0:
        block = prefix or f.read(min(BLOCK, length))
        prefix = b''
        require(block, 'integrity', 'Truncated database backup')
        length -= len(block)
        digest.update(block)
        if not gz:
            yield block
            continue
        while block:
            raw = gz.decompress(block, BLOCK)
            require(not gz.unused_data, 'integrity', 'Unexpected data after gzip stream')
            block = gz.unconsumed_tail
            if raw:
                yield raw
    if gz:
        # Python 2 has no decompressobj.eof. A complete gzip stream (including
        # CRC and size) leaves this sentinel entirely unused.
        require(not gz.decompress(b'!') and gz.unused_data == b'!', 'integrity', 'Incomplete gzip stream')


def native_header(header):
    if header.startswith(b'PGDMP\x01') and len(header) > 32:
        return 'postgres_custom', ''
    fmt = version = ''
    if header.startswith(b'\xef\xbb\xbf'):
        header = header[3:]
    maria = re.compile(br'\d+\.\d+(?:\.\d+)?-mariadb', re.I)
    for line in header.splitlines():
        line = line.strip()
        if not line:
            continue
        if fmt:
            if not line.startswith(b'--'):
                break
            if not line.startswith(b'-- Server version'):
                continue
            # Old installers could run MariaDB mysqldump against external MySQL.
            match = re.match(br'^-- Server version\s+(?:5\.5\.5-)?(\d+\.\d+(?:\.\d+)?)', line)
            if match:
                version = text(match.group(1))
            if maria.search(line):
                fmt = 'mariadb_sql'
            elif re.match(br'^-- Server version\s+(?:5\.7|8\.\d+)\.\d+'
                          br'(?:[-+]\d*(?:ubuntu|debian)[\d.+~-]*)?(?:-log)?$', line, re.I):
                fmt = 'mysql_sql'
            break
        if line == b'-- PostgreSQL database dump':
            return 'postgres_sql', ''
        if line.startswith((b'-- MariaDB dump', b'-- MySQL dump')):
            fmt = 'mariadb_sql' if line.startswith(b'-- MariaDB') or maria.search(line) else 'mysql_sql'
        elif line.startswith(b'-- PostgreSQL database cluster dump') or not line.startswith((b'--', b'#', b'/*')):
            break
    require(fmt, 'format', 'Unknown or unsupported full database dump')
    return fmt, version


def line_starts(stream):
    start = b''
    for block in stream:
        lines = block.split(b'\n')
        lines[0] = (start + lines[0])[:BLOCK]
        start = lines.pop()
        for line in lines:
            yield line.rstrip(b'\r')
    if start:
        yield start.rstrip(b'\r')


def check_sql(stream, postgres):
    footer = b'-- PostgreSQL database dump complete' if postgres else b'-- Dump completed'
    complete = copying = False
    for line in line_starts(stream):
        if copying:
            copying = line != b'\\.'
        elif complete:
            tail = line.strip()
            require(not tail or tail.startswith((b'--', b'\\unrestrict ')) and not tail.startswith(footer),
                    'integrity', 'Unexpected content after SQL dump')
        elif postgres and line.startswith(b'COPY ') and line.endswith(b' FROM stdin;'):
            copying = True
        elif line.startswith(footer):
            complete = True
        elif SWITCH_DB.match(line):
            raise Error('format', 'Multi-database dumps are unsupported')
    require(complete and not copying, 'integrity', 'Incomplete SQL dump')


def file_id(st):
    # Python 2.7 only exposes fractional seconds.
    return '%d:%d:%d:%d:%d' % (st.st_dev, st.st_ino, st.st_size,
                                getattr(st, 'st_mtime_ns', st.st_mtime * 1e9),
                                getattr(st, 'st_ctime_ns', st.st_ctime * 1e9))


def read_backup(f, st, client, restore=None):
    """One pass. Feed the buffered header and the remaining stream to the same consumer."""
    global WRITE_STATE
    f.seek(0)
    digest = hashlib.sha256()
    prefix = f.read(min(len(MAGIC), st.st_size))
    wrapped = prefix == MAGIC
    length = st.st_size
    if wrapped:
        line = f.readline(4096)
        h = json.loads(text(line), object_pairs_hook=unique)
        product, fmt, version, compression = [h[k] for k in ('Product', 'Format', 'Version', 'Compression')]
        require(line.endswith(b'\n') and external(product) and external_format(fmt)
                and isinstance(version, TEXT) and version and not re.search(r'[\0\r\n\t]', version)
                and compression in ('none', 'gzip'), 'integrity', 'Invalid backup envelope')
        length -= f.tell() + digest.digest_size
        digest.update(prefix + line)
        prefix = b''
    else:
        compression = 'gzip' if prefix.startswith(b'\x1f\x8b') else 'none'
    stream = chunks(f, prefix, length, compression, digest)
    head = bytearray()
    while len(head) < BLOCK:
        block = next(stream, None)
        if not block:
            break
        head.extend(block)
    require(head, 'integrity', 'Empty database backup')
    header = bytes(head[:BLOCK])
    stream = itertools.chain((bytes(head),), stream)
    if not wrapped:
        fmt, version = native_header(header)
        product = NATIVE[fmt][0]
    if client:
        # Select the restore tool from the buffered header before any writes.
        if not client.info:
            client.connect(fmt)
        require(product == client.info['product'] and fmt in client.adapter['formats'],
                'product', 'Backup and destination products or formats differ')
    reset = fmt == 'postgres_custom'
    if restore:
        require(not reset or restore.reset_public,
                'reset_required', 'Explicit permission to reset schema public is required')
        require(file_id(os.fstat(f.fileno())) == file_id(st), 'file', 'Backup changed before import')
        WRITE_STATE = 'started'
        client.run('restore', source=stream, DBCTL_FORMAT=fmt, DBCTL_SOURCE_VERSION=version,
                   DBCTL_RESET_PUBLIC=str(int(reset)))
    else:
        if client:
            client.run('verify', source=stream if wrapped else [header], DBCTL_FORMAT=fmt, DBCTL_SOURCE_VERSION=version)
        if not wrapped and not reset:
            check_sql(stream, fmt == 'postgres_sql')
        elif not (wrapped and client):
            for _ in stream:
                pass
    if wrapped:
        trailer = f.read(digest.digest_size)
        require(trailer == digest.digest(), 'integrity', 'Invalid backup checksum')
        digest.update(trailer)
    require(file_id(os.fstat(f.fileno())) == file_id(st), 'file', 'Backup changed while reading')
    info = dict(format=fmt, product=product, engine='mysql' if product == 'mariadb' else product,
                compression=compression, size=st.st_size, sha256=digest.hexdigest(), requires_reset_public=reset)
    if client:
        info['database'] = client.info
    return info


def verify(path, client=None, restore=None, pending=None):
    global WRITE_STATE
    st = os.lstat(path)
    require(stat.S_ISREG(st.st_mode) and st.st_size and not PARTIAL.search(os.path.basename(path)),
            'file', 'Expected a nonempty regular full database backup')
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as f:
        require(os.path.samestat(st, os.fstat(f.fileno())), 'file', 'Backup changed while opening')
        # Only the lock owner's active restore can reuse the preflight. A CLI
        # digest alone never authorizes skipping verification.
        if pending is None:
            info = read_backup(f, st, client)
            if not restore:
                if client:
                    info['file_id'] = file_id(st)
                return info
        else:
            require(restore.instance and pending.get('sha256') and pending.get('file_id') == file_id(st),
                    'file', 'Backup changed since verification')
            info = pending
        require(not restore.sha256 or info['sha256'] == restore.sha256.lower(),
                'integrity', 'Backup SHA-256 mismatch')
        imported = read_backup(f, st, client, restore)
        require(imported['sha256'] == info['sha256'], 'integrity', 'Backup changed during import')
        WRITE_STATE = 'imported'
        return dict(write_state=WRITE_STATE)


def backup(client, directory, compression):
    c = client.cfg
    require(not re.search(r'[/\\\x00\r\n]', c['current']), 'config', 'Invalid CURRENT_VERSION for backup filename')
    directory = directory or join(c['volume'], 'db_backup')
    require(os.path.isabs(directory), 'config', 'Expected an absolute backup directory')
    if not os.path.isdir(directory):
        os.makedirs(directory, 0o700)
    fmt = client.adapter['formats'][0]
    wrapped = fmt not in NATIVE
    digest = hashlib.sha256() if wrapped else None
    gz = zlib.compressobj(6, zlib.DEFLATED, 31) if compression == 'gzip' else None
    ext = '.dbctl' if wrapped else NATIVE[fmt][1] + ('.gz' if gz else '')
    with tempfile.NamedTemporaryFile(dir=directory, prefix='.dbctl-') as f:
        def write(block):
            if digest:
                digest.update(block)
            f.write(block)

        if wrapped:
            h = dict(Product=client.info['product'], Version=client.info['version'], Format=fmt, Compression=compression)
            write(MAGIC + encode(json.dumps(h)) + b'\n')
        client.run('backup', sink=lambda data: write(gz.compress(data) if gz else data), DBCTL_FORMAT=fmt)
        if gz:
            write(gz.flush())
        if digest:
            f.write(digest.digest())
        f.flush()
        os.fsync(f.fileno())
        info = read_backup(f, os.fstat(f.fileno()), client)
        require(info['format'] == fmt, 'format', 'Unexpected export format')
        name = '%s-%s-%s' % (c['name'], c['current'], time.strftime('%Y-%m-%d_%H:%M:%S'))
        if PARTIAL.search(name + ext):
            name += '.full'
        info['path'] = join(directory, name + ext)
        os.link(f.name, info['path'])  # Atomic publication, never overwrite another export.
        return info


def execute(opts, pending=None):
    action = opts.action
    if action == 'verify' and not opts.config:
        return verify(opts.file)
    c = config(opts.config, getattr(opts, 'require', action), getattr(opts, 'confirm_target', None))
    if action == 'check' and opts.offline:
        return {key: c[key] for key in ('engine', 'builtin', 'builtin_redis', 'targets', 'capabilities')}
    directory = tempfile.mkdtemp(prefix='dbctl-')
    try:
        client = Client(c, directory, opts)
        if action in ('verify', 'restore'):
            return verify(opts.file, client, opts if action == 'restore' else None, pending)
        client.connect()
        if action == 'check':
            return client.info
        return backup(client, opts.output_dir, opts.compression)
    finally:
        shutil.rmtree(directory, ignore_errors=True)


def result_line(action, result):
    if action == 'backup':
        return result['path']
    if action == 'restore':
        return result['write_state']
    if action == 'check':
        if 'target' not in result:
            return ''
        return result['target'] + '\t' + result['instance_id']
    line = result['sha256']
    if 'database' in result:
        line += '\t' + result['file_id'] + '\t' + result['format'] + '\t' + result_line('check', result['database'])
    return line


def interrupted(signum, frame):
    raise Error('interrupted', 'Database operation interrupted or timed out')


def main():
    os.umask(0o077)
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGALRM):
        signal.signal(sig, interrupted)
    parser = argparse.ArgumentParser(prog='dbctl')
    commands = parser.add_subparsers(dest='action')
    values = commands.add_parser('values')
    values.add_argument('field', choices=('port', 'image'))
    values.add_argument('engine')
    for action in ('check', 'backup', 'verify', 'restore'):
        p = commands.add_parser(action)
        p.add_argument('--config', required=action != 'verify')
        mode = p.add_mutually_exclusive_group()
        mode.add_argument('--quiet', action='store_true')
        mode.add_argument('--json', action='store_true')
        if action in ('verify', 'restore'):
            p.add_argument('--file', required=True)
        if action in ('check', 'restore'):
            p.add_argument('--confirm-target', type=text, required=action == 'restore')
        if action == 'check':
            p.add_argument('--offline', action='store_true')
            p.add_argument('--require')
        if action == 'backup':
            p.add_argument('--output-dir')
            p.add_argument('--compression', choices=('gzip', 'none'), default='gzip')
        if action == 'restore':
            p.add_argument('--instance', type=text)
            p.add_argument('--sha256')
            p.add_argument('--reset-public', action='store_true')
    opts = parser.parse_args()
    if not opts.action:
        parser.error('action required')
    try:
        if opts.action == 'values':
            packages = adapters(opts.engine)
            if opts.field == 'port':
                print(packages[0]['default_port'])
            else:
                for a in packages:
                    print('\n'.join(a['images'] if opts.engine == 'postgresql' else a['images'][:1]))
            return 0
        if opts.action in ('backup', 'restore'):
            with reserve(opts.action) as pending:
                result = execute(opts, pending)
        else:
            result = execute(opts)
        line = json.dumps(result) if opts.json else result_line(opts.action, result)
        if line:
            print(encode(line) if sys.version_info[0] == 2 else line)
        return 0
    except Error as exc:
        code, message = exc.code, str(exc)
    except zlib.error:
        code, message = 'integrity', 'Corrupt gzip backup'
    except (IOError, OSError) as exc:
        code, message = 'io', 'Database operation failed (%s)' % exc.strerror
    except (ValueError, TypeError, KeyError, AttributeError):
        code, message = 'format', 'Invalid database metadata'
    error = dict(code=code, message=message)
    if opts.action == 'restore':
        error['write_state'] = WRITE_STATE
        if opts.quiet:
            print(WRITE_STATE)
    print(json.dumps(error) if getattr(opts, 'json', False) else code + ': ' + message, file=sys.stderr)
    return 1 if WRITE_STATE == 'not_started' else 2


if __name__ == '__main__':
    sys.exit(main())
