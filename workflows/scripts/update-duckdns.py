#!/usr/bin/env python3
"""Update the three project DuckDNS records without exposing the account token."""

import os
import sys
import urllib.parse
import urllib.request


def main():
    token = os.environ.get("DUCKDNS_TOKEN", "")
    public_ip = sys.argv[1]
    if not token or len(sys.argv) != 2:
        raise SystemExit("DUCKDNS_TOKEN and the master public IPv4 are required")
    query = urllib.parse.urlencode({
        "domains": "desafio-bry,desafio-bry-rancher,desafio-bry-grafana",
        "token": token,
        "ip": public_ip,
    })
    request = urllib.request.Request(
        f"https://www.duckdns.org/update?{query}",
        headers={"User-Agent": "desafio-bry-github-actions"},
    )
    with urllib.request.urlopen(request, timeout=20) as response:
        result = response.read(32).decode("ascii", errors="replace").strip()
    if result != "OK":
        raise SystemExit("DuckDNS rejected the update")
    print("DuckDNS updated successfully")


if __name__ == "__main__":
    main()
