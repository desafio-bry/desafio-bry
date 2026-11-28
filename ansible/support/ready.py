"""Count Ready nodes that belong to the current EC2 inventory."""

import json
import sys

master, *workers = sys.argv[1].split(",")
ready = {
    node["metadata"]["name"]
    for node in json.load(sys.stdin)["items"]
    if not node["metadata"].get("deletionTimestamp")
    and any(
        condition["type"] == "Ready" and condition["status"] == "True"
        for condition in node["status"].get("conditions", [])
    )
}
worker_count = len(ready.intersection(workers))
print(f"Ready master: {master in ready}; Ready workers in the ASG: {worker_count}")
sys.exit(0 if master in ready and worker_count >= 3 else 1)
