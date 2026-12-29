"""Bounded, local copies for JumpGate preflight and release rollback.

The daemon owns the TOML grammar and the merge. The installer only needs the
one-level file list. Neither the live configuration nor its parent directories
are bind-mounted into the candidate container.
"""
import fcntl
import os
import re
import secrets
import stat
from contextlib import ExitStack, contextmanager, suppress

try:
    import tomllib
except ImportError:
    tomllib = None

LIMIT = 256 * 1024
MAIN = "gateway.toml"
BASELINE = MAIN + ".installer-defaults"
DIR = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


def patterns(raw):
    if b"includes" not in raw and b"\\" not in raw:
        return []
    text = raw.decode()
    if tomllib:
        try:
            result = tomllib.loads(text).get("includes", [])
        except ValueError:
            raise ValueError("Invalid gateway.toml") from None
    else:
        # Older installer hosts need no new Python dependency. Accept plain
        # quoted paths in the top-level array, never evaluate the source.
        prefix = re.split(r'(?m)^[ \t]*\[(?=[A-Za-z_\[])', text, maxsplit=1)[0]
        match = re.search(r"""(?m)^[ \t]*["']?includes["']?\s*=\s*""", prefix)
        if not match:
            return []
        tokens = prefix[match.end():].lstrip()
        if not tokens.startswith("["):
            raise ValueError("Expected an includes array")
        # Parse comments only between tokens. A ']' in a comment must not
        # silently truncate the backup, and '#' is legal inside a filename.
        gap = re.compile(r"(?:\s+|#[^\n]*)*")
        quoted = re.compile(r"""(?:"[^"\\\r\n]*"|'[^'\\\r\n]*')""")
        pos = gap.match(tokens, 1).end()
        result = []
        while not tokens.startswith("]", pos):
            item = quoted.match(tokens, pos)
            if not item:
                raise ValueError("Expected plain quoted include paths on this Python version")
            result.append(item.group()[1:-1])
            pos = gap.match(tokens, item.end()).end()
            if tokens.startswith(",", pos):
                pos = gap.match(tokens, pos + 1).end()
            elif not tokens.startswith("]", pos):
                raise ValueError("Invalid includes array")
    if not isinstance(result, list) or len(result) > 64:
        raise ValueError("Invalid includes array")
    for value in result:
        if not isinstance(value, str) or value.count("/") != 1 or "\x00" in value:
            raise ValueError("Expected one-level relative TOML include")
        folder, name = value.split("/")
        if (folder in ("", ".", "..") or name.startswith(".") or not name.endswith(".toml")
                or (name != "*.toml" and any(c in name for c in "*?[]\\"))):
            raise ValueError("Invalid relative TOML include")
    if len(set(result)) != len(result):
        raise ValueError("Duplicate gateway include pattern")
    return result


@contextmanager
def directory_fd(parent, name=None):
    fd = os.open(parent, DIR) if name is None else os.open(name, DIR, dir_fd=parent)
    try:
        yield fd
    finally:
        os.close(fd)


def read(fd, name, limit):
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(name, flags, dir_fd=fd), "rb") as source:
        st = os.fstat(source.fileno())
        if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1 or st.st_size > limit:
            raise ValueError(f"Expected a bounded private regular file: {name}")
        data = source.read(limit + 1)
        if len(data) > limit:
            raise ValueError("Gateway configuration too large")
        return data


def visible_toml(fd):
    names = []
    with os.scandir(fd) as entries:
        for entry in entries:
            if entry.name.endswith(".toml") and not entry.name.startswith("."):
                names.append(entry.name)
                if len(names) > 64:
                    raise ValueError("Too many gateway fragments")
    return names


def ensure_clean(fd):
    try:
        os.stat(".gateway.toml.jumpgate-undo", dir_fd=fd, follow_symlinks=False)
    except FileNotFoundError:
        return
    raise ValueError("Pending JumpGate transaction, recover the running gateway first")


def snapshot(folder):
    files = {}
    if not os.path.lexists(folder):
        return files
    with directory_fd(folder) as fd:
        # Shares the daemon's publication lock. Never capture half a release.
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        ensure_clean(fd)
        for name in (MAIN, BASELINE):
            try:
                files[name] = read(fd, name, 4 * 1024 * 1024)
            except FileNotFoundError:
                pass
        raw = files.get(MAIN, b"")
        remaining = LIMIT - len(raw)
        count = 0
        for pattern in patterns(raw):
            folder, match = pattern.split("/")
            with directory_fd(fd, folder) as sub:
                # Include empty glob directories so the candidate can open them.
                files[folder + "/"] = None
                names = visible_toml(sub) if match == "*.toml" else [match]
                for name in names:
                    if name.startswith(".") or not name.endswith(".toml"):
                        continue
                    key = folder + "/" + name
                    count += 1
                    if count > 64 or key in files:
                        raise ValueError("Too many or duplicate gateway fragments")
                    data = read(sub, name, remaining)
                    remaining -= len(data)
                    files[key] = data
    return files


def discard(fd, name):
    with suppress(FileNotFoundError):
        os.unlink(name, dir_fd=fd)


def install(folder, files, uid, gid, restore=False):
    """Prepare every file before replacing any live policy, main file last."""
    with directory_fd(folder) as parent, ExitStack() as stack:
        fcntl.flock(parent, fcntl.LOCK_EX | fcntl.LOCK_NB)
        ensure_clean(parent)
        dirs = {"": parent}
        for key in files:
            if not key.endswith("/"):
                continue
            name = key[:-1]
            created = False
            try:
                os.mkdir(name, 0o700, dir_fd=parent)
                created = True
            except FileExistsError:
                pass
            sub = stack.enter_context(directory_fd(parent, name))
            dirs[name] = sub
            if created:
                os.fchown(sub, uid, gid)

        if restore:
            # An extra file would silently change the restored wildcard policy.
            # Leave both the backup and the operator's new file intact.
            for pattern in patterns(files[MAIN]):
                subdir, name = pattern.split("/")
                if name == "*.toml" and any(subdir + "/" + item not in files
                                           for item in visible_toml(dirs[subdir])):
                    raise ValueError("Unexpected gateway fragment during rollback")

        staged = []
        for key in sorted(files, key=lambda k: k == MAIN):
            if files[key] is None:
                continue
            sub, name = os.path.split(key)
            dest = dirs[sub]
            with suppress(FileNotFoundError):
                st = os.stat(name, dir_fd=dest, follow_symlinks=False)
                if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
                    raise ValueError(f"Invalid gateway restore target: {key}")
            tmp = ".stage-" + secrets.token_hex(16)
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=dest)
            stack.callback(discard, dest, tmp)
            with os.fdopen(fd, "wb") as out:
                out.write(files[key])
                out.flush()
                os.fchown(fd, uid, gid)
                os.fsync(fd)
            staged.append((dest, tmp, name))

        for dest, tmp, name in staged:
            os.replace(tmp, name, src_dir_fd=dest, dst_dir_fd=dest)
            os.fsync(dest)
