#!/bin/bash
set -euo pipefail
umask 077
operation=$1 bucket=$2 region=$3 digest=$4 argument=$5 environment=$6
case "$operation" in
  master|worker|verify|services) ;;
  *) exit 2 ;;
esac
[[ "$digest" =~ ^[0-9a-f]{64}$ ]]
export AWS_REGION="$region" AWS_DEFAULT_REGION="$region" AWS_PAGER="" AWS_RETRY_MODE=standard AWS_MAX_ATTEMPTS=3
export K3S_BOOTSTRAP_BUCKET="$bucket" K3S_BOOTSTRAP_ENVIRONMENT="$environment" K3S_BOOTSTRAP_REGION="$region"
export DEBIAN_FRONTEND=noninteractive ANSIBLE_NOCOLOR=true ANSIBLE_DISPLAY_ARGS_TO_STDOUT=false
retry() {
  local attempt
  for attempt in 1 2 3; do
    if "$@"; then return 0; fi
    sleep "$((attempt * 5))"
  done
  return 1
}

if ! command -v aws >/dev/null || ! command -v curl >/dev/null || ! command -v iptables >/dev/null || ! dpkg-query -W -f='${db:Status-Status}' python3-venv 2>/dev/null | grep -qx installed; then
  # Canonical's regional EC2 mirror can be HTTP-only. Use the main HTTPS mirrors.
  for sources in /etc/apt/sources.list /etc/apt/sources.list.d/ubuntu.sources; do
    [[ -f "$sources" ]] || continue
    sed -Ei 's#https?://([a-z0-9-]+\.)?ec2\.archive\.ubuntu\.com/ubuntu#https://archive.ubuntu.com/ubuntu#g; s#http://(archive|security)\.ubuntu\.com/ubuntu#https://\1.ubuntu.com/ubuntu#g' "$sources"
  done
  retry timeout 90 apt-get -o Acquire::Retries=2 -o APT::Update::Error-Mode=any update
  retry timeout 240 apt-get -o DPkg::Lock::Timeout=60 install -y --no-install-recommends ca-certificates curl iptables openssl python3-venv unzip
  if ! command -v aws >/dev/null; then
    aws_installer=$(mktemp -d)
    trap 'rm -rf -- "$aws_installer"' EXIT
    retry timeout 240 curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64-2.42.6.zip" -o "$aws_installer/awscliv2.zip"
    unzip -q "$aws_installer/awscliv2.zip" -d "$aws_installer"
    "$aws_installer/aws/install" --bin-dir /usr/local/bin --install-dir /usr/local/aws-cli
    rm -rf -- "$aws_installer"
    trap - EXIT
  fi
fi
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
retry timeout 45 aws s3api get-object --bucket "$bucket" --key "bundles/$environment/$digest.tgz" "$work/bundle.tgz" >/dev/null
printf '%s  %s\n' "$digest" "$work/bundle.tgz" | sha256sum --check --status
tar -xzf "$work/bundle.tgz" -C "$work"
cd "$work"

bash support/on-node.sh "$operation" "$argument"
