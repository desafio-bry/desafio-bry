"""Build deterministic deployment bundles."""

import gzip
import json
import tarfile
import sys
from io import BytesIO
from pathlib import Path

if len(sys.argv) != 4:
    sys.exit("usage: bundle.py <config.json> <output.tgz> <all|worker>")

config_path, output_path = map(Path, sys.argv[1:3])
target = sys.argv[3]
if target not in {"all", "worker"}:
    sys.exit("bundle target must be 'all' or 'worker'")
config = json.loads(config_path.read_text())
roots = (Path("ansible"), Path("helm"))
worker_files = {
    "inventory/local.ini",
    "playbooks/worker.yml",
    "roles/common/tasks/main.yml",
    "roles/common/tasks/install.yml",
    "roles/common/templates/k3s.service.j2",
    "roles/worker/tasks/main.yml",
    "roles/worker/tasks/token.yml",
    "support/on-node.sh",
}
release = json.dumps({
    "k3s_version": config["k3s_version"],
    "ansible_core_version": config["ansible_core_version"],
    "parameter_name": "/k3s-challenge/agent-token",
    "bucket": config["backend_bucket"],
    "bootstrap_environment": config["environment"],
    "region": config["region"],
}, sort_keys=True).encode()

with output_path.open("wb") as output, gzip.GzipFile(filename="", mode="wb", fileobj=output, mtime=0) as zipped:
    with tarfile.open(fileobj=zipped, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        sources = sorted(
            ((root, path) for root in roots for path in root.rglob("*")
             if path.is_file() and path.suffix in {".ini", ".j2", ".json", ".py", ".sh", ".yaml", ".yml"}
             and (target == "all" or (root.name == "ansible" and
                  path.relative_to(root).as_posix() in worker_files))),
            key=lambda item: item[1].as_posix(),
        )
        for root, path in sources:
            if path.is_symlink():
                sys.exit(f"Symlinks are not permitted in the deployment bundle: {path}")
        files = [
            ((path.relative_to(root).as_posix() if root.name == "ansible" else path.as_posix()), path.read_bytes())
            for root, path in sources
        ]
        for name, content in [("release.json", release), *files]:
            member = tarfile.TarInfo(name)
            member.size = len(content)
            member.mode = 0o600
            archive.addfile(member, BytesIO(content))
