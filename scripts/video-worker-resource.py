"""Retain a verified worker archive for remote deployment, without Docker load."""
import fcntl
import hashlib
import json
import os
import re
import shutil
import stat
import sys
import tempfile
from contextlib import nullcontext
from pathlib import Path

ARCHES = {"x86_64": "amd64", "aarch64": "arm64", "loongarch64": "loong64"}
DIGEST = r"[0-9a-f]{64}"


def read_metadata(path):
    if path.is_symlink() or not path.is_file() or path.stat().st_size > 8192:
        raise ValueError(f"Invalid resource metadata: {path}")
    return path.read_text().strip()


def verified_copy(source, target, expected):
    digest = hashlib.sha256()
    with os.fdopen(os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as src:
        if not stat.S_ISREG(os.fstat(src.fileno()).st_mode):
            raise ValueError("Expected a regular worker archive")
        with (target.open("xb") if target else nullcontext()) as dest:
            for chunk in iter(lambda: src.read(1024 * 1024), b""):
                if dest:
                    dest.write(chunk)
                digest.update(chunk)
            if dest:
                dest.flush()
                os.fsync(dest.fileno())
    if digest.hexdigest() != expected:
        raise ValueError("Video Worker archive SHA-256 mismatch")


def package_entry(images, image, arch):
    name = image.rsplit("/", 1)[1]
    archive = images / (name + ".zst")
    if not archive.exists() and not Path(str(archive) + ".sha256").exists():
        archive = images / (name.replace(":", "_") + ".zst")
    image_id = read_metadata(images / (name + ".sha256"))
    alternate = images / (name + ".config.sha256")
    config_id = read_metadata(alternate) if alternate.exists() else image_id
    checksum = read_metadata(Path(str(archive) + ".sha256")).split(" ", 1)[0]
    if not re.fullmatch(DIGEST, checksum) or not all(
        re.fullmatch("sha256:" + DIGEST, value) for value in (image_id, config_id)
    ):
        raise ValueError("Invalid Video Worker archive or image digest")
    return archive, dict(image=image, architecture=arch, image_id=image_id, config_id=config_id,
                         file=f"video-worker-{checksum}.zst", sha256=checksum)


def stage(destination, archive, entry, action):
    # Only data enters the Core volume. Executable scripts always come from
    # the trusted installer. Do not replace the active manifest on a failure.
    for parent in reversed([destination, *destination.parents]):
        if parent.is_symlink():
            raise ValueError(f"Refusing a symlink in the worker resource path: {parent}")
    destination.mkdir(parents=True, exist_ok=True)
    fd = os.open(destination, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        with tempfile.TemporaryDirectory(dir=destination) as tmp:
            path = Path(tmp)
            cached = destination / entry["file"]
            if action == "publish":
                # A different process (including Core) may have changed the
                # volume during the upgrade. Check again before publishing.
                verified_copy(cached, None, entry["sha256"])
            else:
                reuse = cached.is_file() and not cached.is_symlink()
                if reuse:
                    try:
                        verified_copy(cached, None, entry["sha256"])
                    except ValueError:
                        reuse = False
                if reuse:
                    # Reject damaged media even if a previous attempt left a
                    # valid copy. Do not allocate another full archive.
                    verified_copy(archive, None, entry["sha256"])
                else:
                    verified_copy(archive, path / entry["file"], entry["sha256"])
                    (path / entry["file"]).chmod(0o644)
                    os.replace(path / entry["file"], cached)
                    os.fsync(fd)
                if action == "cache":
                    return
            manifest = path / "manifest.json"
            manifest.write_text(json.dumps({"video-worker": entry}, indent=2) + "\n")
            manifest.chmod(0o644)
            os.replace(manifest, destination / "manifest.json")
            os.fsync(fd)
        for old in destination.glob("video-worker-*.zst"):
            if old.name != entry["file"] and re.fullmatch(r"video-worker-" + DIGEST + r"\.zst", old.name):
                old.unlink()
    finally:
        os.close(fd)
    print(f"Video Worker offline resource: {destination}/manifest.json")


def export(target, destination, archive, entry):
    if target.exists() or target.is_symlink():
        raise ValueError("Choose a new directory for the worker export")
    # Support exporting before upgrading (the old local queue may need to
    # drain first). Do not trust a cached manifest to choose an image or hash.
    cached = destination / entry["file"]
    source = cached if cached.is_file() else archive
    with tempfile.TemporaryDirectory(dir=target.parent) as tmp:
        root = Path(tmp) / "node"
        images = root / "images"
        images.mkdir(parents=True)
        for name in ("compose.yml", "compose.ca.yml", "workerctl.sh", "worker.env.example", "README.md"):
            shutil.copyfile(Path(__file__).with_name("video-worker") / name, root / name)
            (root / name).chmod(0o755 if name == "workerctl.sh" else 0o644)
        (root / "image.txt").write_text(entry["image"] + "\n")
        (root / "platform.txt").write_text(f"linux/{entry['architecture']}\n")
        name = entry["image"].rsplit("/", 1)[1]
        verified_copy(source, images / (name + ".zst"), entry["sha256"])
        (images / (name + ".sha256")).write_text(entry["image_id"] + "\n")
        (images / (name + ".config.sha256")).write_text(entry["config_id"] + "\n")
        (images / (name + ".zst.sha256")).write_text(f"{entry['sha256']}  {name}.zst\n")
        root.rename(target)
    print(f"Copy {target.absolute()} to the worker node and run ./workerctl.sh init")


def main(images, destination, image, arch, action, *args):
    arch = ARCHES.get(arch, arch)
    if not re.fullmatch(r"[a-zA-Z0-9_.:/-]+/video-worker:[a-zA-Z0-9_.-]+-ee", image):
        raise ValueError("Invalid enterprise worker image reference")
    if arch not in {"amd64", "arm64", "loong64", "s390x", "ppc64le", "ppc64"}:
        raise ValueError("Unsupported worker platform")
    archive, entry = package_entry(Path(images), image, arch)
    if action in ("stage", "cache", "publish") and not args:
        stage(Path(destination), archive, entry, action)
    elif action == "export" and len(args) == 1:
        export(Path(args[0]), Path(destination), archive, entry)
    else:
        raise ValueError("Expected stage, cache, publish or export DIRECTORY")


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (OSError, ValueError) as exc:
        sys.exit(f"Video Worker resource failed: {exc}")
