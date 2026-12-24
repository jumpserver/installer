"""Read the legacy site certificate mount without modifying the ACME source."""
import hashlib
import os
from pathlib import Path
import re
import ssl
import stat
import tempfile

# Match the size and symlink limits of the JDMC adapter (Go os.Root).
MAX_BYTES = 256 * 1024
MAX_LINKS = 8


def read_site_file(root, name):
    """Follow relative links under an open directory, including during rotation."""
    parents = [root]
    todo = list(reversed(Path(name).parts))
    links = 0
    try:
        while todo:
            part = todo.pop()
            if part == "..":
                if len(parents) == 1:
                    raise ValueError("certificate link escapes the mounted certificate directory")
                os.close(parents.pop())
                continue
            directory = parents[-1]
            info = os.stat(part, dir_fd=directory, follow_symlinks=False)
            if stat.S_ISLNK(info.st_mode):
                links += 1
                target = Path(os.readlink(part, dir_fd=directory))
                if links > MAX_LINKS or target.is_absolute():
                    raise ValueError("certificate links must be relative and resolve inside the mount")
                todo.extend(reversed(target.parts))
                continue
            # Do not follow a link substituted between stat() and open().
            flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
            if todo:
                parents.append(os.open(part, flags | os.O_DIRECTORY, dir_fd=directory))
                continue
            if not stat.S_ISREG(info.st_mode):
                break
            with os.fdopen(os.open(part, flags, dir_fd=directory), "rb") as file:
                if not stat.S_ISREG(os.fstat(file.fileno()).st_mode):
                    break
                data = file.read(MAX_BYTES + 1)
                if len(data) > MAX_BYTES:
                    raise ValueError("site certificate file exceeds 256 KiB")
                return data
        raise ValueError("expected a regular site certificate file")
    finally:
        for fd in reversed(parents[1:]):
            os.close(fd)


def site_filename(config, name, nginx):
    """Map legacy bind-mount paths to names inside the certificate directory."""
    # Match only the two known mount prefixes. Never resolve a renewal link
    # here or fall back to a basename from an unrelated absolute path.
    for root in (config / "nginx" / "cert", Path("/etc/nginx/cert")):
        prefix = str(root) + "/"
        if name.startswith(prefix):
            name = name[len(prefix):]
            break
    path = Path(name)
    if not name or path.is_absolute() or ".." in path.parts or name == "." or str(path) != name \
            or any(c in name for c in ("\n", "\r", "\x00")):
        raise ValueError("expected a relative site certificate filename or a path inside the certificate mount")
    if nginx and not re.fullmatch(r"[A-Za-z0-9_./-]+", name):
        raise ValueError("invalid NGINX certificate filename")
    return name


def site_pair(config, https, cert_name, key_name, nginx):
    """Validate the same byte snapshot used by probes and gateway preparation."""
    parent = config / "nginx"
    certs = parent / "cert"
    # Only the read-only certificate source may itself be an ACME directory link.
    for path in (parent, parent / "gm_certs"):
        if path.is_symlink() or (path.exists() and not path.is_dir()):
            raise ValueError(f"expected a real configuration directory: {path}")
    if certs.is_symlink() or certs.exists():
        if not certs.is_dir() or certs.resolve() == Path("/"):
            raise ValueError(f"invalid certificate directory: {certs}")
    if https in ("", "0"):
        return None

    port = https.rsplit(":", 1)[-1]
    if not port.isdigit() or not 1 <= int(port) <= 65535:
        raise ValueError("invalid HTTPS_PORT")
    names = (site_filename(config, cert_name or "server.crt", nginx),
             site_filename(config, key_name or "server.key", nginx))

    if not cert_name and not key_name and not certs.is_symlink() and not any(
            os.path.lexists(certs / name) for name in names):
        return None

    root = os.open(certs, os.O_RDONLY | os.O_DIRECTORY)
    try:
        pair = tuple(read_site_file(root, name) for name in names)
    finally:
        os.close(root)
    # Validate the exact bytes read above. Never reopen a rotating source path.
    with tempfile.TemporaryDirectory(prefix="jms-site-") as tmp:
        cert, key = Path(tmp) / "cert", Path(tmp) / "key"
        cert.write_bytes(pair[0])
        with os.fdopen(os.open(key, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "wb") as out:
            out.write(pair[1])
        ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(cert, key, password=b"")
    # The legacy example has a publicly available private key.
    pem = pair[0].split(b"-----END CERTIFICATE-----", 1)[0] + b"-----END CERTIFICATE-----"
    digest = hashlib.sha256(ssl.PEM_cert_to_DER_cert(pem.decode("ascii"))).hexdigest()
    if digest == "57ade7a26129bef6dd57cb03a00e4a767469b8bded3cae148e163d71676f9d09":
        return None
    return pair

# Legacy JDMC names on the host, stable role-specific names in the private mount.
GM_FILES = ("server.crt", "server.key", "server_enc.chain.crt", "server_enc.key")
TLCP_FILES = ("sign.crt", "sign.key", "enc.crt", "enc.key")
# The old, dormant GMSSL demo identity. Never enable the test credentials.
EXAMPLE_LEAVES = (
    "63461a5e8c43e5e8a342bd1e77a4a8711616dfc05fa7e692353e34a93f02cccc",
    "e05e8c4e762fcfb93833466d2efab68a73b182a8cc3d46dafa047c048b12eb77",
)


def gm_bundle(config):
    directory = config / "nginx/gm_certs"
    if directory.is_symlink():
        raise ValueError("expected a real GM certificate directory")
    if not any(os.path.lexists(directory / name) for name in GM_FILES):
        return None
    fd = os.open(directory, os.O_DIRECTORY | os.O_RDONLY | os.O_NOFOLLOW)
    try:
        files = tuple(read_site_file(fd, name) for name in GM_FILES)
    finally:
        os.close(fd)
    if not all(files):
        raise ValueError("TLCP needs four nonempty certificate and key files")
    examples = []
    for chain, digest in zip(files[::2], EXAMPLE_LEAVES):
        leaf = chain.split(b"-----END CERTIFICATE-----", 1)[0] + b"-----END CERTIFICATE-----"
        examples.append(hashlib.sha256(ssl.PEM_cert_to_DER_cert(leaf.decode("ascii"))).hexdigest() == digest)
    if all(examples):
        return None
    if any(examples):
        raise ValueError("cannot mix GM demo and site certificates")
    return files
