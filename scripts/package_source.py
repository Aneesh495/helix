"""Build and verify the explicit, relocatable Helix native source kit."""
import argparse
import hashlib
import io
import json
from pathlib import Path, PurePosixPath
import subprocess
import sys
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
LIST = "scripts/source_files.txt"
MANIFEST = "MANIFEST.json"
FORMAT = "helix-native-source-v1"
MAX_FILES = 2048
MAX_BYTES = 64 * 1024 * 1024
ROOT_FILES = {".editorconfig", ".formatter.exs", ".gitattributes", "LICENSE",
              "README.md", "SECURITY.md", "mix.exs"}
PREFIXES = ("lib/", "test/", "docs/", "c_src/", "clients/", "pages-counter/", "scripts/")


def sha(value):
    return hashlib.sha256(value).hexdigest()


def permitted(name):
    path = PurePosixPath(name)
    return (not path.is_absolute() and "\\" not in name and ":" not in name
            and name == path.as_posix()
            and all(part not in ("", ".", "..") for part in path.parts)
            and (name in ROOT_FILES or name.startswith(PREFIXES)))


def source_names(root):
    names = (root / LIST).read_text(encoding="utf-8").splitlines()
    if (not names or names != sorted(set(names)) or LIST not in names
            or not all(permitted(name) for name in names)):
        raise ValueError("invalid source file allowlist")
    return names


def read_source(root, name):
    path = root / name
    if not path.is_file() or path.is_symlink() or any(
        parent.is_symlink() for parent in path.parents if parent != root
        and root in parent.parents
    ):
        raise ValueError(f"not a regular source file: {name}")
    if root.resolve() not in path.resolve().parents:
        raise ValueError(f"source path escaped root: {name}")
    return path.read_bytes()


def source_data(root):
    root = root.resolve()
    data = {name: read_source(root, name) for name in source_names(root)}
    if len(data) >= MAX_FILES or sum(map(len, data.values())) > MAX_BYTES:
        raise ValueError("source kit exceeds bounded archive scope")
    return data


def make_manifest(data):
    return {"format": FORMAT, "files": {
        name: {"sha256": sha(value), "bytes": len(value)}
        for name, value in sorted(data.items())
    }}


def manifest_bytes(data):
    return (json.dumps(make_manifest(data), sort_keys=True, indent=2) + "\n").encode()


def check_tracked(root):
    tracked = subprocess.check_output(["git", "-C", str(root), "ls-files", "-z"])
    expected = sorted(name.decode() for name in tracked.split(b"\0") if name
                      and permitted(name.decode()))
    actual = source_names(root)
    if expected != actual:
        raise ValueError(f"source allowlist mismatch: missing={sorted(set(expected)-set(actual))}, "
                         f"extra={sorted(set(actual)-set(expected))}")
    print(f"Tracked source scope: {len(actual)} files")


def pack(output, root=ROOT):
    data = source_data(root)
    data[MANIFEST] = manifest_bytes(data)
    if sum(map(len, data.values())) > MAX_BYTES:
        raise ValueError("source kit exceeds bounded archive scope")
    output = Path(output).resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(dir=output.parent, delete=False) as stream:
            temporary = Path(stream.name)
            with tarfile.open(fileobj=stream, mode="w", format=tarfile.USTAR_FORMAT) as archive:
                for name, value in sorted(data.items()):
                    member = tarfile.TarInfo(name)
                    member.size = len(value)
                    member.mode = 0o644
                    member.mtime = member.uid = member.gid = 0
                    archive.addfile(member, io.BytesIO(value))
        temporary.replace(output)
    finally:
        if temporary is not None and temporary.exists():
            temporary.unlink()
    print(f"Source kit: {len(data)-1} files; SHA256 {sha(output.read_bytes())}")


def verified_archive(archive_path):
    data = {}
    total = 0
    with tarfile.open(archive_path, mode="r:") as archive:
        for member in archive:
            name = member.name
            if (not member.isfile() or name in data
                    or (name != MANIFEST and not permitted(name))
                    or member.uid != 0 or member.gid != 0 or member.mtime != 0
                    or member.mode != 0o644):
                raise ValueError(f"unexpected archive member: {name}")
            total += member.size
            if len(data) >= MAX_FILES or total > MAX_BYTES:
                raise ValueError("source kit exceeds bounded archive scope")
            stream = archive.extractfile(member)
            if stream is None:
                raise ValueError(f"missing member data: {name}")
            data[name] = stream.read()
    manifest = data.pop(MANIFEST, None)
    if manifest is None or manifest != manifest_bytes(data):
        raise ValueError("archive manifest does not match exact member bytes")
    names = data.get(LIST, b"").decode().splitlines()
    if names != sorted(data):
        raise ValueError("archive source allowlist does not match members")
    return data, manifest


def verify(archive_path, root=None):
    data, manifest = verified_archive(archive_path)
    if root is not None:
        if source_data(root) != data:
            raise ValueError("archive bytes do not match source tree")
    print(f"Verified {len(data)} source files against manifest")
    return data, manifest


def extract(archive_path, destination):
    data, manifest = verify(archive_path)
    destination = Path(destination)
    if destination.is_symlink() or (destination.exists() and any(destination.iterdir())):
        raise ValueError("extraction requires an empty destination")
    destination.mkdir(parents=True, exist_ok=True)
    for name, value in sorted({**data, MANIFEST: manifest}.items()):
        output = destination / name
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_bytes(value)
    print(f"Extracted {len(data)} source files")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("pack"); p.add_argument("archive", type=Path)
    p = sub.add_parser("verify"); p.add_argument("archive", type=Path)
    p.add_argument("--tree", type=Path)
    p = sub.add_parser("extract"); p.add_argument("archive", type=Path)
    p.add_argument("destination", type=Path)
    sub.add_parser("check-tracked")
    args = parser.parse_args()
    try:
        if args.command == "pack":
            pack(args.archive)
        elif args.command == "verify":
            verify(args.archive, args.tree)
        elif args.command == "extract":
            extract(args.archive, args.destination)
        else:
            check_tracked(ROOT)
    except (ValueError, OSError, tarfile.TarError, UnicodeError, subprocess.CalledProcessError) as exc:
        print(f"Source kit verification failed: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
