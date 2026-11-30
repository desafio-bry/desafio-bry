#!/usr/bin/env python3
"""Read the deployment manifest and emit only validated, non-secret data."""

import ipaddress
import json
import re
import sys
from pathlib import Path

import yaml


class UniqueKeysLoader(yaml.SafeLoader):
    def construct_mapping(self, node, deep=False):
        result = {}
        for key_node, value_node in node.value:
            key = self.construct_object(key_node, deep=deep)
            if type(key) is not str or key in result:
                raise ValueError(f"Invalid or repeated key: {key!r}")
            result[key] = self.construct_object(value_node, deep=deep)
        return result


# Accept only the literal YAML spellings true and false as booleans.
UniqueKeysLoader.yaml_implicit_resolvers = {
    key: [(tag, pattern) for tag, pattern in resolvers if tag != "tag:yaml.org,2002:bool"]
    for key, resolvers in yaml.SafeLoader.yaml_implicit_resolvers.items()
}
UniqueKeysLoader.add_implicit_resolver("tag:yaml.org,2002:bool", re.compile(r"^(true|false)$"), ["t", "f"])
LIVE = {"terraform", "master", "workers"}
SERVICES = {"rancher", "monitoring", "application"}
FUTURE = {"argocd"}


def require(predicate, message):
    if not predicate:
        raise ValueError(message)


def keys(value, expected, field):
    require(type(value) is dict and set(value) == set(expected), f"Invalid fields in {field}")


def match(value, pattern, field):
    require(type(value) is str and re.fullmatch(pattern, value), f"Invalid {field}")


def ipv4(value):
    require(type(value) is str, "CIDR must be an IPv4 string")
    return ipaddress.IPv4Network(value, strict=True)


def load():
    config = yaml.load(Path("pipeline.yaml").read_text(), Loader=UniqueKeysLoader)
    keys(config, """
        destroy account_id region availability_zone prefix environment backend_bucket
        master_type k3s_version ansible_core_version network stages
    """.split(), "pipeline.yaml")
    require(type(config["destroy"]) is bool, "destroy must be a YAML boolean")
    match(config["account_id"], r"668721779305", "account_id")
    match(config["region"], r"[a-z]{2}-[a-z]+-[0-9]+", "region")
    match(config["availability_zone"], re.escape(config["region"]) + r"[a-z]", "availability_zone")
    match(config["prefix"], r"k3s-challenge", "prefix")
    match(config["environment"], r"[a-z][a-z0-9-]{0,23}", "environment")
    match(config["backend_bucket"], r"k3s-challenge-668721779305-[a-z0-9][a-z0-9-]{0,28}[a-z0-9]", "backend_bucket")
    match(config["master_type"], r"t3a?\.medium", "master_type")
    match(config["k3s_version"], r"v1\.[0-9]+\.[0-9]+\+k3s[0-9]+", "k3s_version")
    match(config["ansible_core_version"], r"[0-9]+\.[0-9]+\.[0-9]+", "ansible_core_version")
    keys(config["network"], {"vpc_cidr", "subnet_cidr", "admin_cidr"}, "network")
    net = config["network"]
    vpc, subnet = ipv4(net["vpc_cidr"]), ipv4(net["subnet_cidr"])
    require(16 <= vpc.prefixlen <= 28 and 16 <= subnet.prefixlen <= 28 and subnet.subnet_of(vpc), "Invalid AWS VPC or subnet size")
    for cidr in ("10.42.0.0/16", "10.43.0.0/16"):
        require(not vpc.overlaps(ipv4(cidr)), f"VPC overlaps the K3s default range {cidr}")
    if net["admin_cidr"] is not None:
        require(ipv4(net["admin_cidr"]).prefixlen >= 1, "admin_cidr cannot allow all IPv4")
    keys(config["stages"], LIVE | SERVICES | FUTURE, "stages")
    require(all(type(value) is bool for value in config["stages"].values()), "stages must be YAML booleans")
    require(not any(config["stages"][key] for key in FUTURE), "The Argo CD stage is reserved and must be false")
    enabled = {stage for stage in LIVE if config["stages"][stage]}
    service_stages = {stage for stage in SERVICES if config["stages"][stage]}
    require(not service_stages or service_stages == SERVICES, "Rancher, monitoring, and application are installed together in the post-workers job")
    require(not enabled or "terraform" in enabled, "Master/workers require Terraform")
    require("workers" not in enabled or "master" in enabled, "Workers require master convergence")
    require(not service_stages or {"terraform", "master", "workers"}.issubset(enabled), "Helm services require Terraform, master, and workers")
    require(not config["destroy"] or enabled == LIVE, "Destroy requires all infrastructure stages enabled")
    return config


if __name__ == "__main__":
    try:
        if sys.argv[1:]:
            raise ValueError("Unknown configuration operation")
        print(json.dumps(load()))
    except (ValueError, TypeError, OSError, yaml.YAMLError) as error:
        sys.exit(f"Invalid deployment configuration: {error}")
