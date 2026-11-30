#!/bin/bash
set -euo pipefail
operation=$1 argument=$2
work=$PWD

if [[ "$operation" == verify ]]; then
  timeout 15 /usr/local/bin/k3s kubectl get --raw=/readyz >/dev/null
  timeout 15 /usr/local/bin/k3s kubectl get nodes -o json | python3 support/ready.py "$argument"
  exit
fi

ansible_version=$(python3 -c 'import json; print(json.load(open("release.json"))["ansible_core_version"])')
[[ "$ansible_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
venv="/opt/k3s-bootstrap/ansible-$ansible_version"
mkdir -p /opt/k3s-bootstrap
if [[ ! -x "$venv/bin/ansible-playbook" ]]; then
  python3 -m venv "$venv"
  timeout 120 "$venv/bin/pip" --disable-pip-version-check install "ansible-core==$ansible_version"
fi
export ANSIBLE_ROLES_PATH="$work/roles" K3S_BOOTSTRAP_MASTER="$argument"
export K3S_BOOTSTRAP_BUNDLE="$work"
"$venv/bin/ansible-playbook" -i inventory/local.ini "playbooks/$operation.yml" -e @release.json
