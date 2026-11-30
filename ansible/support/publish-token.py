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


def fail(message, detail=""):
    # AWS CLI errors should not contain the secret, but redact it defensively
    # before allowing Ansible/SSM to display the diagnostic.
    safe_detail = detail.replace(token, "[REDACTED]")
    safe_detail = re.sub(r"K10[0-9a-f]{64}::[^\s\"']*", "[REDACTED]", safe_detail)
    safe_detail = safe_detail.strip()[:1200]
    sys.exit(f"{message}: {safe_detail}" if safe_detail else message)


result = put_parameter(request)
if result.returncode and "(ParameterAlreadyExists)" in result.stderr:
    del request["Tags"]
    request["Overwrite"] = True
    result = put_parameter(request)
if result.returncode:
    fail("Parameter Store rejected the SecureString write", result.stderr)
try:
    response = json.loads(result.stdout)
except json.JSONDecodeError:
    fail("AWS CLI returned an invalid response while writing the SecureString")
if not response.get("Version"):
    fail("Parameter Store did not confirm the SecureString write")
