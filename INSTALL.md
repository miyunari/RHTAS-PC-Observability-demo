# Observability + Trusted Signing POC on OpenShift

Installation guide in two parts:

1. **Tracing stack** — COO with the distributed tracing UI plugin
   (web console: *Observe → Traces*), Tempo storing traces in S3 (single
   MinIO container on a small PVC), and the OpenTelemetry operator
   ([`pre/00`–`03`](pre/)).
2. **Trusted artifact signing** — RHTAS (Fulcio, Rekor, Trillian, CT log,
   TUF, TSA) and the sigstore policy-controller wired together, plus a
   playground namespace for CI builds and deploy/verify experiments
   ([`pre/04`–`06`](pre/), [`scripts/wire-policy-controller.sh`](scripts/)).

Everything is persisted as declarative YAML and applied with `oc` in
numbered order:

| File | Contents |
|------|----------|
| `pre/00-namespaces.yaml` | namespaces `minio` and `observability` |
| `pre/01-minio.yaml` | MinIO: PVC (10 Gi), Deployment (1 container), Service |
| `pre/02-coo-subscription.yaml` | OLM subscription for COO |
| `pre/03-observability-installer.yaml` | S3 key Secret + `ObservabilityInstaller` CR |
| `pre/04-rhtas.yaml` | namespace `rhtas`, RHTAS operator subscription, `Securesign` CR |
| `pre/05-policy-controller.yaml` | ns `policy-controller-operator`, operator subscription, `PolicyController` CR |
| `pre/06-playground.yaml` | namespace `playground` (policy-enforced) + `signer` ServiceAccount |
| `pre/07-cosign-tracing-build.yaml` | ns `trace-signer` + `signer` SA + BuildConfig: instrumented cosign from the `miyunari/cosign` tracing branch → ImageStream `cosign-tracing:tracing` |
| `pre/08-trace-signer.yaml` | `trace-signer` Deployment: signs a growing file every 60 s with keyless cosign (trace generator) |
| `pre/09-rhtas-dashboard.yaml` | MonitoringStack (in-cluster Prometheus for RHTAS) + Monitoring UIPlugin + Perses datasource & RHTAS dashboard |
| `pre/10-tuf-otel-build.yaml` | binary BuildConfig: otelhttp-instrumented TUF file server (drop-in for the stock httpd tuf) |
| `pre/11-policy-prober.yaml` | prober: creates soon-denied pods in `playground` every 60 s (admission-flow trace generator) |
| `pre/12-signed-workload-rbac.yaml` | registry RBAC for the signed-image flow (signature push/pull) |
| `scripts/wire-policy-controller.sh` | applies `TrustRoot` + `ClusterImagePolicy` connecting policy-controller to RHTAS |
| `scripts/sign-workload-image.sh` | signs an internal-registry image as `playground/signer` and runs the admission test (the full keyless round) |
| `pre/13-rhtas-alerts.yaml` | PrometheusRule with signing/availability alerts + Alertmanager UI route |
| `pre/14-rhtas-dashboard-v2.yaml` | "RHTAS Signing Overview v2" Perses dashboard (rhtas-console-ui inspired) |
| `scripts/mirror-service-monitors.sh` | mirrors RHTAS ServiceMonitors into the `monitoring.rhobs` group the COO Prometheus watches |
| `scripts/set-otel-images.sh` | swaps RHTAS/policy-controller images for OTel-instrumented builds (see `docs/image-overrides.md`) |

> **Portability:** these manifests are re-applied on fresh test clusters
> regularly. All cluster-specific values are therefore kept out of the
> static YAML — either read from the cluster at apply time (the wiring
> script) or covered by platform-wide patterns (Fulcio's ROSA meta-issuer).
> Files call out anything that may need adjusting for a different platform.

Tested on: ROSA 4.19.6 (AWS, default storage class `gp3-csi`), COO `v1.5.5`
and `v1.5.6`, tempo-product `v0.22.0-6`, opentelemetry-product `v0.158.0`,
RHTAS `v1.5.1` and `v1.5.2`, policy-controller-operator `v1.1.2` and
`v1.1.3` (December 2026).

---

# Part 1 — Tracing stack

## Architecture

```
                                        web console
                                            │  Observe → Traces
                                            ▼
                            UIPlugin "distributed-tracing" (cluster-scoped,
                            deployed by COO; queries authorized via OAuth)
                                            │
                                            ▼  tenant "application"
  apps / OTLP ├────────────► TempoStack gateway ──► querier / query-frontend
  4317 grpc   │               (OpenShift auth)              │
  4318 http   │                                              ▼
  Jaeger/Zipkin│                                        compactor ──► S3 bucket "tempo"
              ▼                                              ▲         (MinIO, 10 Gi PVC)
  OpenTelemetryCollector "tracing" ──► distributor ──────────┘         (ingester → compactor)
  (k8sattributes, batch)
```

- **Namespace `minio`** — MinIO, the same recipe the tempo-operator upstream
  e2e tests use (an Alpine-based image shipping the `minio` binary, buckets
  created via `mkdir`, credentials `tempo` / `supersecret`).
  `quay.io/minio/minio` needs authenticated pulls since mid-2025, hence the
  upstream test-utils image.
- **Namespace `observability`** — the COO-managed stack:
  `TempoStack/tracing`, `OpenTelemetryCollector/tracing`, and the object
  storage secret COO derives from the `ObservabilityInstaller` CR.
- **Namespace `openshift-operators`** — COO itself, plus the
  `tempo-product` and `opentelemetry-product` subscriptions that COO creates
  (and owns) when the tracing capability is enabled.

The `ObservabilityInstaller` CR (`observability.openshift.io/v1alpha1`) is
the single switch: COO installs the two operators it needs, deploys the
TempoStack (gateway + tenant `application`, queried with the console user's
OAuth token), deploys the OTel collector that fans traces into it, and
creates the tracing UI plugin.

> **Note:** `ObservabilityInstaller` is a TechPreview API — appropriate for
> a POC, worth knowing for production planning.

## Prerequisites

- `oc` logged in as cluster-admin (`oc whoami`).
- A default storage class for the MinIO PVC (check with `oc get sc`).
- Cluster egress to `quay.io` (COO images) and `ghcr.io` (MinIO image);
  operator content comes from the in-cluster `redhat-operators` catalog.

## Install

### 1. Namespaces

```sh
oc apply -f pre/00-namespaces.yaml
```

### 2. MinIO (S3 on a PVC)

```sh
oc apply -f pre/01-minio.yaml
oc rollout status deployment/minio -n minio
```

Verify the bucket exists (it is created by `mkdir` at server start):

```sh
oc exec -n minio deploy/minio -- ls /storage
# tempo
```

### 3. Cluster Observability Operator

```sh
oc apply -f pre/02-coo-subscription.yaml
```

Wait until the CSV is `Succeeded` (takes a minute or two):

```sh
oc get csv -n openshift-operators | grep cluster-observability
# cluster-observability-operator.v1.5.5   ...   Succeeded
```

> The operator also needs its CRDs to be *established* before the next step;
> if step 4 fails with `no matches for kind "ObservabilityInstaller"`, wait a
> few seconds and re-run the apply.

### 4. Tracing capability

```sh
oc apply -f pre/03-observability-installer.yaml
```

COO now creates the `tempo-product` and `opentelemetry-product`
subscriptions and rolls out the stack. Progress:

```sh
oc get observabilityinstaller tracing -n observability -w
# status conditions: Reconciled=True; status shows Tempo and OpenTelemetry versions
```

Wait for the operators COO installs:

```sh
oc get csv -n openshift-operators | grep -E 'tempo-operator|opentelemetry-operator'
# tempo-operator.v0.22.0-6            ...   Succeeded
# opentelemetry-operator.v0.158.0-…   ...   Succeeded
```

### 5. Verify

```sh
oc get tempostack -n observability
# NAME     AGE   READY   STATS   STORAGE   VERSION
# tracing  10m   True    ...     s3        ...

oc get pods -n observability
# tempo-tracing-compactor-…        1/1 Running
# tempo-tracing-distributor-…      1/1 Running
# tempo-tracing-gateway-…          1/1 Running
# tempo-tracing-ingester-…         1/1 Running
# tempo-tracing-querier-…          1/1 Running
# tempo-tracing-query-frontend-…   1/1 Running
# tracing-collector-…              1/1 Running   (OTel collector)

oc get uiplugin distributed-tracing
# NAME                 TYPE                 SUPPORTED   AVAILABLE   ...
# distributed-tracing  DistributedTracing   True        True
```

The console should now show **Observe → Traces** (a refresh of the browser
may be needed). Select the `tracing` TempoStack in the namespace dropdown.

### 6. Smoke test: send traces

The upstream test-utils image also ships `telemetrygen`:

```sh
oc run telemetrygen -n observability --rm -i --restart=Never \
  --image=ghcr.io/grafana/tempo-operator/test-utils:sha-0fc5ef0 \
  -- telemetrygen traces --otlp-insecure \
     --otlp-endpoint tracing-collector.observability.svc.cluster.local:4317 \
     --traces 10
```

Then open *Observe → Traces* in the console, select the `tracing`
TempoStack, and search. Alternatively, check that trace data landed in the
bucket:

```sh
oc exec -n minio deploy/minio -- ls /storage/tempo
# (one or more UUID-named block directories)
```

## What COO created (for reference)

Besides the resources above, the interesting generated objects are:

```sh
oc get secret coo-tracing-tempo -n observability -o yaml   # TempoStack object-storage secret (s3)
oc get subscription -n openshift-operators                 # includes tempo-product, opentelemetry-product
oc get otelcol -n observability                            # collector: OTLP/Jaeger/Zipkin → Tempo gateway
oc get consoleplugin -A | grep tracing                     # distributed-tracing-console-plugin
```

If you ever need to manage the operators yourself instead, set
`spec.capabilities.tracing.operators.install: false` on the
`ObservabilityInstaller` and create the two subscriptions manually
(packages `tempo-product` and `opentelemetry-product`, channel `stable`,
source `redhat-operators`).

---

# Part 2 — RHTAS + policy controller

## Architecture

```
                 CI build (playground ns)                    admission
      cosign sign ── projected SA token ─┐                    ┌── pod create (labeled ns)
             │                           ▼                    ▼
             │                    Fulcio (CA)          policy-controller webhook
             ├── cert + SCT ──► Rekor (CT log)         (policy.rhtas.com)
             │                           │                    │  ClusterImagePolicy
             ▼                           ▼                    │  keyless: Fulcio URL
        Trillian (Merkle DB)        CT log                 │  identity: playground/signer SA
             ▲                           │                  │  ctlog: Rekor URL
             └───────────────────────────┘                  ▼  trust: TUF root
                                                        TrustRoot ← TUF (RHTAS)
```

- **Namespace `rhtas`** — the `Securesign` CR rolls out Fulcio, Rekor
  (+ Redis), Trillian (+ auto-created MariaDB), the CT log, TUF and TSA.
  Route URLs for each service are published in the CR's status.
- **Namespace `policy-controller-operator`** — the policy-controller
  webhook. It only acts on namespaces labeled `policy.rhtas.com/include:
  "true"`.
- **Namespace `playground`** — labeled for enforcement, containing the
  `signer` ServiceAccount that CI builds will sign with. Only images
  signed by this identity (verified against RHTAS) can run there.
- **Wiring** — `scripts/wire-policy-controller.sh` applies the
  cluster-scoped `TrustRoot` (TUF mirror + root) and `ClusterImagePolicy`
  (keyless authority pinned to the `signer` SA, Rekor CT log, RFC 3161
  timestamps). Both need values that only exist after RHTAS is running
  (service URLs, TUF root, cluster OIDC issuer), which the script reads
  from the cluster — that's why they are not static files in `pre/`.

## Install

### 7. RHTAS

```sh
oc apply -f pre/04-rhtas.yaml
```

If the apply fails with `no matches for kind "Securesign"`, the operator
CRD is not established yet — wait for the CSV and re-run:

```sh
oc get csv -n openshift-operators | grep rhtas     # wait for Succeeded
oc apply -f pre/04-rhtas.yaml
```

Wait for the instance to become ready (a few minutes; Trillian's database
is provisioned first):

```sh
oc get securesign -n rhtas -w
# NAME                      STATUS   REKOR URL   FULCIO URL   TUF URL
# trusted-artifact-signer   Ready    https://…   https://…    https://…
```

### 8. Policy controller

```sh
oc apply -f pre/05-policy-controller.yaml
```

Same CRD caveat as above (`no matches for kind "PolicyController"` → wait
for the CSV, re-run). Then wait for the webhook deployment:

```sh
oc rollout status deployment/policy-controller-webhook -n policy-controller-operator
```

### 9. Playground namespace

```sh
oc apply -f pre/06-playground.yaml
```

### 10. Wire policy-controller to RHTAS

```sh
scripts/wire-policy-controller.sh
```

The script waits for the RHTAS service URLs, fetches the TUF root, reads
the cluster's service-account OIDC issuer, and applies `TrustRoot` +
`ClusterImagePolicy`. It is idempotent and cluster-agnostic (env overrides:
`RHTAS_NS`, `PLAYGROUND_NS`, `SIGNER_SA`).

### 11. Roll out the OTel-instrumented component builds

```sh
scripts/set-otel-images.sh
```

Swaps fulcio-server, trillian-logserver, tsa-server and the
policy-controller webhook to the instrumented builds
(`ghcr.io/miyunari/*:tracing-1`, `ghcr.io/miyunari/policy-controller-webhook:tracing-2`)
and sets the OTel enablement/exporter env vars. The policy-controller
image is already part of `pre/05`; the RHTAS components are swapped by
patching `RELATED_IMAGE_*` in the rhtas-operator **CSV** (OLM reverts
direct deployment patches). Idempotent — re-run after any RHTAS operator
upgrade. Details, caveats and overrides: `docs/image-overrides.md`.

### 12. Continuous signing workload (trace generator)

Builds the instrumented cosign (from the `miyunari/cosign` `tracing`
branch) into the internal registry and runs a pod that keyless-signs a
growing file every 60 s — generating the full signing trace flow
(cosign → Fulcio / TSA / Rekor, Rekor → Trillian) in the console
*Observe → Traces*:

```sh
oc apply -f pre/07-cosign-tracing-build.yaml
oc start-build -n trace-signer cosign-tracing   # takes ~5-10 min
oc logs -n trace-signer build/cosign-tracing-1 -f
oc apply -f pre/08-trace-signer.yaml
oc logs -n trace-signer deploy/trace-signer -f
# round 1: signed ok
```

The workload runs in the dedicated (unlabeled) `trace-signer` namespace:
the build pod uses unsigned base images, which the policy-enforced
`playground` would deny — and Fulcio's meta-issuer accepts any cluster
service-account token, so keyless signing works with the workload's own
`signer` identity. Everything talks to the RHTAS services via in-cluster
service DNS — no cluster-specific values. Tune the cadence with the
`SIGN_INTERVAL` env var on the deployment.

### 13. RHTAS metrics dashboard (console)

RHTAS ships ServiceMonitors but no dashboards. This wires the COO in-cluster
monitoring stack + Perses into the console — *Observe → Dashboards (Perses)*,
select the `rhtas` namespace and the **RHTAS Overview** dashboard:

```sh
oc apply --server-side -f pre/09-rhtas-dashboard.yaml
scripts/mirror-service-monitors.sh      # see the NOTE in pre/09 header
```

What this deploys:

- `MonitoringStack/rhtas` — a 2-replica Prometheus in ns `rhtas` selecting
  ServiceMonitors labeled `app.kubernetes.io/part-of=trusted-artifact-signer`.
  The obo Prometheus watches the `monitoring.rhobs/v1` ServiceMonitor group,
  but RHTAS creates `monitoring.coreos.com/v1` monitors — the mirror script
  bridges that gap (re-run it after RHTAS changes).
- `UIPlugin/monitoring` (type Monitoring, Perses enabled, Dev Preview) —
  deploys the Perses server and adds the console menu.
- `PersesDatasource/rhtas-prometheus` + `PersesDashboard/rhtas-overview` —
  panels: components up, certificates issued, tlog entries, Trillian tree
  size, TSA cert validity, signing rates, HTTP request rates by component,
  API latencies p99 (Rekor/Fulcio/TSA), Trillian gRPC traffic.

The Prometheus API is also directly usable for ad-hoc queries
(`http://rhtas-prometheus.rhtas.svc.cluster.local:9090`, plain HTTP, no
auth from inside the cluster).

### 14. Signed-image admission (the full keyless round)

Signs the `cosign-tracing` image as `playground/signer` — the identity
the ClusterImagePolicy accepts — and runs it in the policy-enforced
namespace. This is the positive path through the whole stack:
**cosign → Fulcio (cert) + Rekor (tlog) + TSA (timestamp) → signature in
the registry → webhook verification (TUF trust material, Fulcio/Rekor
checks) → pod admitted**.

```sh
oc apply -f pre/12-signed-workload-rbac.yaml
scripts/sign-workload-image.sh
# ...
# Signed. Signature stored in the image repository (tag sha256-*.sig).
# Pod signed-test is RUNNING — admitted by keyless verification!
```

What the script does (cluster-state driven, idempotent):

- mints two tokens for `playground/signer`: an audience-`sigstore`
  TokenRequest for Fulcio (Fulcio validates `aud` == clientID) and a
  classic long-lived token for registry auth (registry TokenReview
  rejects audience-bound tokens)
- runs a one-shot signing Job with the instrumented cosign — including
  `cosign initialize` against the RHTAS TUF (needed to verify tlog
  inclusion with the private stack's keys; the public Sigstore TUF
  fails with "not enough verified log entries")
- starts `pod/signed-test` in `playground` running the signed digest

Notes:

- The webhook gets `SSL_CERT_FILE` set to the service CA (it must fetch
  the signature manifest from the internal registry).
- The cosign image is built from the `miyunari/cosign` `tracing` branch,
  which includes two fixes on top of the original patch (registry client
  vs tracingTransport; os/architecture stamping for the OpenShift
  registry). Either build flavor in pre/07 produces the same image.
  1. `internal/tracing.BaseTransport` — keeps the registry client
     working when tracing is enabled (upstream branch panics)
  2. `pkg/oci/empty` os/architecture stamping — the OpenShift registry
     rejects signature indexes without platform info

### 15. Alerts and the v2 dashboard

```sh
oc apply -f pre/13-rhtas-alerts.yaml
oc apply --server-side -f pre/14-rhtas-dashboard-v2.yaml
```

- **Alerts** (evaluated by the MonitoringStack Prometheus, label-selected
  like the ServiceMonitors): `SigningWorkloadStalled` /
  `TransparencyLogStalled` (the trace-signer workload signs once a
  minute — a stall means keyless signing is failing),
  `Fulcio/Rekor/TSAHighErrorRate` (failing signing requests, 5xx),
  `TrillianGRPCErrors`, `RHTASComponentDown`,
  `TSACertificateExpiringSoon`. The Alertmanager web UI is exposed at
  route `rhtas-alertmanager` (the console's Observe → Alerting page only
  shows platform alerts).
- **RHTAS Signing Overview v2** (Observe → Dashboards (Perses)):
  inspired by the official
  [rhtas-console-ui](https://github.com/securesign/rhtas-console-ui) —
  whose own Monitoring page is still a placeholder. Organized as
  certificate health / signing activity / transparency log / errors /
  availability. Note: there are no revoked/pending/active/expired cert
  metrics — keyless Fulcio certificates are ephemeral (no revocation by
  design); trust-root certificate status lives in TUF metadata, not in
  Prometheus.

To see an alert fire: `oc -n trace-signer scale deploy/trace-signer --replicas=0`
— `SigningWorkloadStalled` goes pending after ~5 min, firing after ~7.

## Verify

Unsigned images must now be rejected in the playground namespace:

```sh
oc run unsigned-test -n playground --restart=Never --image=registry.k8s.io/pause:3.9
# Error from server (BadRequest): admission webhook "policy.rhtas.com" denied
# the request: validation failed: failed policy: rhtas-cluster-image-policy: …
```

(An unlabeled namespace still admits the same image — enforcement is
opt-in per namespace via the `policy.rhtas.com/include` label.)

Status of the wiring:

```sh
oc get trustroot rhtas-trust-root
oc get clusterimagepolicy rhtas-cluster-image-policy
oc get validatingwebhookconfigurations | grep rhtas
```

Signing (positive-path) verification happens as part of the CI build
experiments in the playground: build → `cosign sign` with a projected
`signer` SA token → deploy, admitted by the webhook.

## Troubleshooting

**Part 1 (tracing):**

- **`ObservabilityInstaller` stuck not Reconciled**: check
  `oc describe observabilityinstaller tracing -n observability` and the COO
  pod logs: `oc logs -n openshift-operators deploy/cluster-observability-operator`.
- **TempoStack not ready**: `oc describe tempostack tracing -n observability`;
  most commonly an object-storage problem — check the MinIO pod is running
  and the credentials match (`tempo` / `supersecret`).
- **Plugin page empty / no TempoStack selectable**: the plugin lists
  TempoStacks cluster-wide; confirm `oc get uiplugin distributed-tracing`
  reports `AVAILABLE=True` and that your user can list TempoStacks
  (`oc get tempostacks -A`).
- **Traces not showing**: wait ~30 s after the smoke test (ingester→compactor
  round trip), then re-run the search with a wider time range.

**Part 2 (signing):**

- **`Securesign` not Ready**: `oc describe securesign trusted-artifact-signer -n rhtas`
  and `oc get pods -n rhtas` (the Trillian DB must be up before the trees
  are created).
- **Wiring script times out**: it waits for `status.url` on the
  Fulcio/Rekor/TUF CRs — make sure the Securesign instance is Ready first.
- **Admission denies everything, even good images**: check
  `oc logs -n policy-controller-operator deploy/policy-controller-webhook`;
  a TUF/trust-root problem shows up as `x509: certificate signed by unknown
  authority` in denial messages — re-run the wiring script to refresh the
  TrustRoot after a RHTAS reinstall.

**General:**

- The `oc` client used while writing this guide was 4.8 against a 4.19
  server; it works, but occasionally logs
  `Unexpected error when reading response body` on large responses —
  upgrading `oc` removes the noise.

## Teardown

Part 2 (reverse order of application):

```sh
oc delete clusterimagepolicy rhtas-cluster-image-policy
oc delete trustroot rhtas-trust-root
oc delete -f pre/06-playground.yaml
oc delete -f pre/05-policy-controller.yaml
oc delete -f pre/04-rhtas.yaml      # removes operator subscription and instance
```

Part 1:

```sh
oc delete -f pre/03-observability-installer.yaml   # removes stack, collector, plugin, operator subs
oc delete -f pre/02-coo-subscription.yaml
oc delete -f pre/01-minio.yaml
oc delete -f pre/00-namespaces.yaml                # also deletes the PVC with the trace data
```
