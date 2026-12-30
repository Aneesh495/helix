"""Deterministic source-only archive for isolated native CRDT delta algebra."""
import hashlib
import io
import json
from pathlib import Path
import sys
import tarfile

ROOT = Path(__file__).resolve().parents[1]
FILES = (
    "LICENSE",
    "docs/DELTA_ALGEBRA_SOURCE.md",
    "lib/helix/crdt/type.ex",
    "lib/helix/crdt/causal_context.ex",
    "lib/helix/crdt/pn_counter.ex",
    "lib/helix/crdt/aw_set.ex",
    "test/helix/crdt_delta_laws_test.exs",
    "test/helix/crdt_delta_model_test.exs",
    "scripts/verify_delta_source.exs",
    "scripts/package_delta_source.py",
)


def main():
    data = {name: (ROOT / name).read_bytes() for name in FILES}
    manifest = {name: hashlib.sha256(value).hexdigest() for name, value in data.items()}
    data["MANIFEST.json"] = (json.dumps(manifest, sort_keys=True, indent=2) + "\n").encode()
    with tarfile.open(sys.argv[1], "w", format=tarfile.USTAR_FORMAT) as archive:
        for name, value in sorted(data.items()):
            member = tarfile.TarInfo(name)
            member.size = len(value)
            member.mode = 0o644
            member.mtime = member.uid = member.gid = 0
            archive.addfile(member, io.BytesIO(value))
    print("Source tar SHA256:", hashlib.sha256(Path(sys.argv[1]).read_bytes()).hexdigest())


if __name__ == "__main__":
    main()
