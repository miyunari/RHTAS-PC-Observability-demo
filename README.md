# RHTAS-PC-Observability-demo

OpenTelemetry tracing and monitoring for RHTAS and the sigstore policy-controller on OpenShift.

## What this is

A self-contained demo that makes keyless signing *observable*: every
`cosign sign` and every admission decision becomes a distributed trace
spanning the components involved (cosign → Fulcio → Rekor → Trillian, and
policy-controller → TUF), next to OpenShift console dashboards and
alerting for the RHTAS stack.

It runs instrumented builds of the sigstore components
([miyunari forks](https://github.com/miyunari?tab=repositories), tag
`tracing-1`/`tracing-2`) in place of the stock RHTAS images.

## Install

Three Red Hat operators are installed from the in-cluster
`redhat-operators` catalog — all three are subscribed automatically by the
manifests, no manual OperatorHub clicking needed:

| Operator | Provides | Red Hat Ecosystem Catalog |
|----------|----------|---------------------------|
| Cluster Observability Operator | TempoStack, OpenTelemetry collector, the tracing and monitoring console plugins, Perses dashboards | [catalog page](https://catalog.redhat.com/software/containers/cluster-observability-operator/cluster-observability-rhel9-operator/67d8108d8c8eb4cfc1e40656) |
| Red Hat Trusted Artifact Signer | Fulcio, Rekor, Trillian, CT log, TUF, TSA | [catalog page](https://catalog.redhat.com/software/containers/rhtas/rhtas-rhel9-operator/65e79775f4abd6689b4f056c) |
| RHTAS Policy Controller Operator | the sigstore policy-controller admission webhook | [catalog page](https://catalog.redhat.com/software/containers/rhtas/policy-controller-rhel9-operator/684c3637e9bee0b505a2c854) |

> The policy controller is **a separate operator with its own subscription
> and CSV** (`policy-controller-operator`) — it is not installed by the
> RHTAS operator. It is, however, part of the Red Hat Trusted Artifact
> Signer product: its CSV declares
> `valid-subscription: ["Red Hat Trusted Artifact Signer"]`, so no extra
> entitlement is needed. [`pre/05-policy-controller.yaml`](pre/05-policy-controller.yaml)
> subscribes it for you.

Everything else is declarative YAML in [`pre/`](pre/) plus a few scripts that
read cluster state at apply time — see **[INSTALL.md](INSTALL.md)** for the
full walkthrough (steps 1–15, ~25 min on a fresh cluster). Short version:
apply `pre/00`–`pre/06` in order (waiting for each operator's CSV), run
`scripts/wire-policy-controller.sh`, build the two in-cluster images, then
`scripts/set-otel-images.sh` to swap in the instrumented builds.

---

# Observing the demo

## 0. The load generators are already running

Two workloads produce continuous traffic as soon as the install finishes —
no need to generate load by hand:

| Workload | Namespace | What it does | Cadence |
|----------|-----------|--------------|---------|
| `trace-signer` | `trace-signer` | keyless-signs a growing file with the instrumented cosign (Fulcio cert → Rekor tlog entry → TSA timestamp) | every 60 s |
| `policy-prober` | `trace-signer` | creates a pod with an unsigned image in the policy-enforced `playground` namespace, which the webhook **denies** | every 60 s |

Check that they are working:

```sh
oc -n trace-signer logs deploy/trace-signer --tail=3
# round 12: signed ok

oc -n trace-signer logs deploy/policy-prober --tail=3
# round 12: denied by policy webhook (as expected)
```

Change the cadence if you want more or less load:

```sh
oc -n trace-signer set env deploy/trace-signer SIGN_INTERVAL=20
oc -n trace-signer set env deploy/policy-prober PROBE_INTERVAL=20
```

## 1. Watch the signing traces

Open the console and go to **Observe → Traces**, select the `tracing`
TempoStack in the `observability` namespace:

```sh
oc whoami --show-console
```

Query for a signing round:

```
{ resource.service.name = "cosign" }
```

Each trace is one `cosign sign-blob` round: the `sign` operation span with
child spans to Fulcio (`/api/v2/signingCert`), the TSA
(`/api/v1/timestamp`) and Rekor (`/api/v1/log/entries`) — and, because the
RHTAS components run instrumented builds too, the **server-side spans from
Fulcio and the timestamp authority join the same trace**.

![cosign sign-blob trace: the sign operation with client spans to Fulcio, TSA and Rekor, and the Fulcio / timestamp-authority server spans nested underneath](docs/images/trace-cosign-sign-blob.png)

## 2. Watch the admission traces

```
{ resource.service.name = "policy-controller-webhook" }
```

Every pod creation in the `playground` namespace triggers the
`policy.rhtas.com` webhook. At first glance the trace looks odd — a pile of
spans all belonging to the same service — but it is one admission decision
and its outgoing registry calls:

```
POST /validations                     ← root: the admission request (API server → webhook), 234 ms
├─ GET registry.k8s.io/v2/            401  ← registry handshake: "auth?" (expected, not an error)
├─ GET registry.k8s.io/token?...      200  ← anonymous pull token for pause:3.9
├─ GET .../pause/manifests/sha256-…   307  ← manifest lookup → redirect
├─ GET ...docker.pkg.dev/...          200  ← manifest fetched
├─ GET .../pause/blobs/sha256:…       307  ← signature blob lookup → redirect
└─ GET ...s3.dualstack.us-east-1...   200  ← blob fetched (no signature in it)
```

So the `401` and the `307`s are the normal Docker Registry protocol
(challenge → token → redirects), not failures. The decision itself is the
last step: no signature was found for the image, so the webhook denies the
pod — which is exactly what the prober expects.

Note what is **not** in this trace: for a completely unsigned image the
webhook never reaches Fulcio, Rekor or TUF — there is nothing to verify, so
it short-circuits after the registry lookup. The TUF and verification spans
appear in §3 and §4.

## 3. See trace continuation into TUF

The RHTAS `tuf` component is a static file server (stock `httpd`), so it
normally ends a trace. This demo replaces it with a small
[otelhttp-instrumented Go file server](images/tuf-otel/main.go), so the
webhook's trust-material fetches continue into a server span:

```
{ resource.service.name = "policy-controller-webhook" } && { resource.service.name = "tuf" }
```

The webhook fetches TUF material at startup — to produce fresh traces on
demand, restart it:

```sh
oc -n policy-controller-operator rollout restart deploy/policy-controller-webhook
```

You will see mostly `200`s plus one `404` for `2.root.json` — that is the
TUF client checking for a key rotation that has not happened, not a
failure.

![Trace detail: a policy-controller-webhook client span fetching 1.targets.json with the tuf server span nested underneath, both in the same trace](docs/images/trace-webhook-tuf.png)

## 4. Run the full keyless round (sign → verify → admit)

The one-shot script signs an image as the `playground/signer` identity —
the exact identity the `ClusterImagePolicy` accepts — and then starts a pod
with it, which the webhook **admits**:

```sh
scripts/sign-workload-image.sh
# Signed. Signature stored in the image repository (tag sha256-*.sig).
# Pod signed-test is RUNNING — admitted by keyless verification!
```

This is the positive counterpart to the prober's denials: cosign → Fulcio +
Rekor + TSA → signature in the registry → webhook verification → admitted.

The signing half shows up as a `cosign: sign` trace (as opposed to the
`sign-blob` rounds of the continuous workload):

![Trace detail: cosign sign of a container image, with Fulcio and timestamp-authority server spans nested under the cosign client spans](docs/images/trace-cosign-sign-image.png)

## 5. Metrics dashboards

**Observe → Dashboards (Perses)**, namespace `rhtas`:

- **RHTAS Overview** — components up, certificates issued, tlog entries,
  Trillian tree size, TSA certificate validity, signing rates, request
  rates and API latency percentiles.
- **RHTAS Signing Overview v2** — the same data organized like the
  [rhtas-console-ui](https://github.com/securesign/rhtas-console-ui)
  (certificate health / signing activity / transparency log / errors /
  availability).

Watch the counters climb while the load generators run.

![RHTAS Overview dashboard in Observe > Dashboards (Perses): components up, certificates issued, tlog entries, Trillian tree size, TSA certificate validity, signing rate, request rates and API latency percentiles](docs/images/dashboard-rhtas-overview.png)

The Prometheus behind them is also directly queryable from inside the
cluster at `http://rhtas-prometheus.rhtas.svc.cluster.local:9090` (plain
HTTP, no auth).

## 6. Trigger an alert

The stack ships alerts for a stalled signing workload, failing signing
requests (5xx), Trillian gRPC errors, components being down and TSA
certificate expiry ([`pre/13-rhtas-alerts.yaml`](pre/13-rhtas-alerts.yaml)).

Stop the signer and watch `SigningWorkloadStalled` fire:

```sh
oc -n trace-signer scale deploy/trace-signer --replicas=0
# pending after ~5 min, firing after ~7 min

oc -n rhtas get route rhtas-alertmanager -o jsonpath='https://{.spec.host}{"\n"}'
```

Bring the load back:

```sh
oc -n trace-signer scale deploy/trace-signer --replicas=1
```

> The OpenShift console's *Observe → Alerting* page only shows platform
> alerts, so these are viewed in the MonitoringStack's own Alertmanager via
> the route above.

## Reference

- [INSTALL.md](INSTALL.md) — full installation, verification and teardown
- [docs/image-overrides.md](docs/image-overrides.md) — how the instrumented
  images are swapped in, the available builds, and the metric inventory
