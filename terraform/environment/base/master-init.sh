#!/bin/bash
set -euo pipefail
if systemctl is-active --quiet amazon-ssm-agent.service; then
  systemctl enable amazon-ssm-agent.service
else
  if ! timeout 60 snap list amazon-ssm-agent >/dev/null 2>&1; then
    timeout 240 snap install amazon-ssm-agent --classic
  fi
  timeout 60 snap start --enable amazon-ssm-agent
  systemctl is-active --quiet snap.amazon-ssm-agent.amazon-ssm-agent.service
fi
