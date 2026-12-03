#!/usr/bin/env bash
# Mirror the RHTAS ServiceMonitors into the group the COO stack watches.
#
# The RHTAS operator creates its ServiceMonitors as monitoring.coreos.com/v1
# (the upstream prometheus-operator API), but the COO MonitoringStack deploys
# an obo Prometheus that only discovers ServiceMonitors of its own
# monitoring.rhobs/v1 group. This script copies every RHTAS ServiceMonitor
# (selected by label) into the monitoring.rhobs group, keeping name,
# namespace, labels and spec — so the MonitoringStack's resourceSelector
# (app.kubernetes.io/part-of=trusted-artifact-signer) picks them up.
#
# Idempotent; re-run after RHTAS component changes (new ServiceMonitors,
# changed selectors/endpoints).
#
# Usage: scripts/mirror-service-monitors.sh
# Env overrides: RHTAS_NS, SM_SELECTOR
set -euo pipefail

NS="${RHTAS_NS:-rhtas}"
SELECTOR="${SM_SELECTOR:-app.kubernetes.io/part-of=trusted-artifact-signer}"

say() { printf '\033[1m%s\033[0m\n' "$*"; }

say "Mirroring ServiceMonitors (${SELECTOR}) in namespace ${NS} to monitoring.rhobs/v1 ..."

oc get servicemonitor.monitoring.coreos.com -n "$NS" -l "$SELECTOR" -o json | python3 -c '
import json, subprocess, sys

sms = json.load(sys.stdin)["items"]
if not sms:
    sys.exit("no monitoring.coreos.com ServiceMonitors found - is RHTAS deployed?")
for sm in sms:
    md = sm["metadata"]
    labels = {k: v for k, v in md.get("labels", {}).items()}
    mirror = {
        "apiVersion": "monitoring.rhobs/v1",
        "kind": "ServiceMonitor",
        "metadata": {
            "name": md["name"],
            "namespace": md["namespace"],
            "labels": labels,
        },
        "spec": sm["spec"],
    }
    subprocess.run(
        ["oc", "apply", "-f", "-"],
        input=json.dumps(mirror).encode(),
        check=True,
    )
'

say "Done. The MonitoringStack Prometheus (rhtas) now discovers these targets."
say "Check: oc -n ${NS} get servicemonitor.monitoring.rhobs"
