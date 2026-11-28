"""Fail if project resources exist outside this root module's state."""

import json
import subprocess
import sys
from pathlib import Path

phase, state_path = sys.argv[1:]
project = "k3s-challenge"
state = json.loads(Path(state_path).read_text() or "{}")
managed = {
    (resource["type"], instance["attributes"]["id"])
    for resource in state.get("resources", [])
    if resource["mode"] == "managed"
    for instance in resource["instances"]
    if instance.get("attributes", {}).get("id")
}


def aws(*arguments, missing=None):
    result = subprocess.run(["aws", *arguments, "--output", "json"], capture_output=True, text=True)
    if result.returncode:
        if missing and f"({missing})" in result.stderr:
            return {}
        sys.exit(f"Inventory check failed for {' '.join(arguments[:2])}: {result.stderr.strip()}")
    return json.loads(result.stdout)


def check(resource_type, objects, id_field):
    for resource in objects:
        identity = resource[id_field]
        if (resource_type, identity) not in managed:
            sys.exit(
                f"{resource_type} {identity} exists outside the {phase} state. "
                "Stop deployment and restore the correct S3 state version or review a manual import."
            )


def ec2(operation, output, *filters):
    return aws("ec2", operation, "--filters", *filters)[output]


tag = f"Name=tag:Project,Values={project}"
if phase == "base":
    scoped = (tag,)
    for operation, result_field, resource_type, id_field in [
        ("describe-vpcs", "Vpcs", "aws_vpc", "VpcId"),
        ("describe-subnets", "Subnets", "aws_subnet", "SubnetId"),
        ("describe-internet-gateways", "InternetGateways", "aws_internet_gateway", "InternetGatewayId"),
        ("describe-route-tables", "RouteTables", "aws_route_table", "RouteTableId"),
        ("describe-security-groups", "SecurityGroups", "aws_security_group", "GroupId"),
        ("describe-security-group-rules", "SecurityGroupRules", None, "SecurityGroupRuleId"),
    ]:
        for item in ec2(operation, result_field, *scoped):
            tf_type = resource_type or f"aws_vpc_security_group_{'egress' if item['IsEgress'] else 'ingress'}_rule"
            check(tf_type, [item], id_field)
    reservations = ec2(
        "describe-instances", "Reservations", tag, "Name=tag:Node,Values=master",
        "Name=instance-state-name,Values=pending,running,shutting-down,stopping,stopped",
    )
    check("aws_instance", (instance for row in reservations for instance in row["Instances"]), "InstanceId")
    for node in ("master", "worker"):
        name = f"{project}-{node}"
        for api, flag, tf_type, field, name_key in [
            ("get-role", "--role-name", "aws_iam_role", "Role", "RoleName"),
            ("get-instance-profile", "--instance-profile-name", "aws_iam_instance_profile", "InstanceProfile", "InstanceProfileName"),
        ]:
            result = aws("iam", api, flag, name, missing="NoSuchEntity")
            if result:
                check(tf_type, [result[field]], name_key)
elif phase == "workers":
    check(
        "aws_autoscaling_group",
        aws("autoscaling", "describe-auto-scaling-groups", "--auto-scaling-group-names", f"{project}-workers")["AutoScalingGroups"],
        "AutoScalingGroupName",
    )
    check(
        "aws_launch_template",
        ec2("describe-launch-templates", "LaunchTemplates", f"Name=launch-template-name,Values={project}-workers"),
        "LaunchTemplateId",
    )
else:
    sys.exit("Expected the base or workers state.")
