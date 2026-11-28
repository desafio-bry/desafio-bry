"""Publish the local agent token without putting the value in argv or stdout."""

import json
import re
import subprocess
import sys
from pathlib import Path

token_file = Path("/var/lib/rancher/k3s/server/agent-token")
if token_file.is_symlink():
    sys.exit("K3s has not configured a separate agent token.")
token = token_file.read_text().strip()
if not re.match(r"^K10[0-9a-f]{64}::", token):
    sys.exit("K3s did not write a secure agent token.")
request = {
    "Name": sys.argv[1],
    "Type": "SecureString",
    "Tier": "Standard",
    "KeyId": "alias/aws/ssm",
    "Tags": [{"Key": "Project", "Value": "k3s-challenge"}],
    "Value": token,
}


def put_parameter(payload):
    return subprocess.run(
        ["aws", "ssm", "put-parameter", "--cli-input-json", "file:///dev/stdin", "--output", "json"],
        input=json.dumps(payload),
        text=True,
        capture_output=True,
        timeout=18,
        check=False,
    )


result = put_parameter(request)
if result.returncode and "(ParameterAlreadyExists)" in result.stderr:
    del request["Tags"]
    request["Overwrite"] = True
    result = put_parameter(request)
if result.returncode or not json.loads(result.stdout).get("Version"):
    sys.exit("Parameter Store did not confirm the SecureString write.")
