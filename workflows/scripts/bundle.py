"""Build a deterministic archive containing only the local Ansible source."""

import gzip
import json
import tarfile
import sys
from io import BytesIO
from pathlib import Path

config_path, output_path = map(Path, sys.argv[1:])
config = json.loads(config_path.read_text())
root = Path("ansible")
release = json.dumps({
    "k3s_version": config["k3s_version"],
    "ansible_core_version": config["ansible_core_version"],
    "parameter_name": "/k3s-challenge/agent-token",
}, sort_keys=True).encode()

with output_path.open("wb") as output, gzip.GzipFile(filename="", mode="wb", fileobj=output, mtime=0) as zipped:
    with tarfile.open(fileobj=zipped, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        sources = sorted(
            path for path in root.rglob("*")
            if path.is_file() and path.suffix in {".ini", ".j2", ".py", ".yml", ".sh"}
        )
        for path in sources:
            if path.is_symlink():
                sys.exit(f"Symlinks are not permitted in the Ansible bundle: {path}")
        files = [(path.relative_to(root).as_posix(), path.read_bytes()) for path in sources]
        for name, content in [("release.json", release), *files]:
            member = tarfile.TarInfo(name)
            member.size = len(content)
            member.mode = 0o600
            archive.addfile(member, BytesIO(content))
