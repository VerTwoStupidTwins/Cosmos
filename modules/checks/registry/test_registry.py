"""Check links between the web, monitoring and systemd declarations on every host."""

import json
import sys
from pathlib import Path


def validate(hosts):
    urls = set()
    for host, data in hosts.items():
        listeners = set()
        for name, site in data["sites"].items():
            label = f"{host}/{name}"
            if site["url"] in urls:
                yield f"{label} duplicates a site URL"
            urls.add(site["url"])
            if site["backendHost"] not in hosts:
                yield f"{label} has no known backend host"
            if not site["healthPath"].startswith("/") or site["healthUrl"] != site["url"] + site["healthPath"]:
                yield f"{label} has an inconsistent health endpoint"
            for unit in site["monitoredUnits"]:
                if not (data["units"].get(unit) or {}).get("enable"):
                    yield f"{label} monitors missing or disabled unit {unit}"
            listener = site["listener"]
            if listener is None:
                continue
            if listener in listeners:
                yield f"{label} duplicates listener {listener}"
            listeners.add(listener)
            if (site["kind"] != "local" or not site["backendPort"]
                    or data["listeners"].get(listener) != site["backendPort"]):
                yield f"{label} needs a matching local TCP listener"


if __name__ == "__main__":
    hosts = json.loads(Path(sys.argv[1]).read_text())["hosts"]
    errors = list(validate(hosts))
    if errors:
        sys.exit("\n".join(errors))
    sites = [site for host in hosts.values() for site in host["sites"].values()]
    print(f"{len(hosts)} hosts, {len(sites)} sites, "
          f"{sum(bool(s['monitoredUnits']) for s in sites)} sites linked to local units")
