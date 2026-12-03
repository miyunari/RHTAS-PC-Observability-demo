# Replacing component images (for OTel-instrumented builds)

How to swap the images of the RHTAS components and the policy-controller
webhook — the mechanisms differ, because the two operators are built
differently. Verified against operator sources (securesign/secure-sign-operator
and securesign/policy-controller-operator, versions matching RHTAS 1.5 /
policy-controller-operator 1.1).

## TL;DR

| Component | Image override mechanism | Persistent? |
|-----------|--------------------------|-------------|
| policy-controller webhook | `PolicyController` CR field `spec.policy-controller.webhook.image` | yes — first-class, operator-reconciled |
| RHTAS components (Fulcio, Rekor, Trillian, CT log, TUF, TSA) | `RELATED_IMAGE_*` env vars in the **rhtas-operator CSV** | until the subscription upgrades to a new CSV (re-run the script) |

## Policy-controller webhook — via the CR (clean)

The operator is a Helm operator (chart = sigstore policy-controller chart,
dependency alias `policy-controller`), and **the `PolicyController` CR spec is
the chart values**. The chart exposes the webhook image and extra env
directly:

```yaml
apiVersion: rhtas.charts.redhat.com/v1alpha1
kind: PolicyController
metadata:
  name: policy-controller
  namespace: policy-controller-operator
spec:
  policy-controller:
    webhook:
      image:
        repository: quay.io/<you>/policy-controller-otel
        version: v0.13.1-otel        # tag; or "sha256:<digest>" for digest pinning
        pullPolicy: Always
      env:                           # extra env vars, rendered into the container
        OTEL_EXPORTER_OTLP_ENDPOINT: http://tracing-collector.observability.svc.cluster.local:4317
        OTEL_EXPORTER_OTLP_PROTOCOL: grpc
        OTEL_SERVICE_NAME: policy-controller-webhook
      # ... keep the existing webhookName / namespaceSelector / etc. fields
```

Notes:

- Image reference format: if `version` starts with `sha256:` the chart
  renders `repository@sha256:…`, otherwise `repository:version`.
- The chart also supports `webhook.envFrom` (configmap/secret refs — handy if
  you'd rather keep OTel config out of the CR), `webhook.extraArgs`,
  `webhook.podAnnotations`, `webhook.volumes/volumeMounts`, and
  `serviceMonitor.enabled` (metrics).
- The operator's validating webhook only enforces that the CR lives in the
  `policy-controller-operator` namespace — no restriction on images.
- The `leasescleanup` job image is also settable (`spec.leasescleanup.image`)
  but is irrelevant for tracing.

Apply = `oc apply` / `oc edit` the CR; the operator re-renders the chart.
This survives reboots and reconciles — nothing to re-patch.

## RHTAS components — via the operator CSV

The `Securesign` CR has **no per-component image field** (only
`imagePullSecrets`, and per-component `initContainers` / `volumes` /
`volumeMounts`). All component images are resolved by the operator with
this precedence:

```
operator CLI flag  >  RELATED_IMAGE_* env var  >  defaults baked into the operator image
```

The natural place for the env vars seems to be the OLM-created operator
deployment (`rhtas-operator-controller-manager` in `openshift-operators`),
which already declares all `RELATED_IMAGE_*` vars — **but patching it
directly does not work**: OLM re-syncs the deployment from its CSV within
minutes and reverts the patch (verified live — the patched replicaset was
rolled out, then killed, and the env vars reset to the stock digests).

The source of truth OLM syncs from is the **CSV**. Patch the env vars in
`clusterserviceversion/rhtas-operator.v<version>` instead:

```sh
oc -n openshift-operators get csv rhtas-operator.v1.5.1 -o json > csv.json
# edit spec.install.spec.deployments[0].spec.template.spec.containers[0].env
# (set the RELATED_IMAGE_* values), then:
oc replace -f csv-patched.json
```

OLM picks up the CSV change in seconds, rolls the operator with the new
env, and the operator re-reconciles all component deployments to the new
images (controller-runtime enqueues every existing `Securesign` on
startup — no manual trigger needed). This is what
`scripts/set-otel-images.sh` does.

Full env-var → component mapping:

| Env var | Component (deployment in ns `rhtas`) |
|---------|----------------------------------------|
| `RELATED_IMAGE_FULCIO_SERVER` | fulcio-server |
| `RELATED_IMAGE_REKOR_SERVER` | rekor-server |
| `RELATED_IMAGE_REKOR_REDIS` | rekor-redis |
| `RELATED_IMAGE_BACKFILL_REDIS` | rekor backfill cronjob |
| `RELATED_IMAGE_TRILLIAN_LOG_SERVER` | trillian-logserver |
| `RELATED_IMAGE_TRILLIAN_LOG_SIGNER` | trillian-logsigner |
| `RELATED_IMAGE_TRILLIAN_DB` | trillian-db (MariaDB) |
| `RELATED_IMAGE_CREATETREE` | *-createtree jobs |
| `RELATED_IMAGE_TRILLIAN_NETCAT` | trillian db init helper |
| `RELATED_IMAGE_CTLOG` | ctlog |
| `RELATED_IMAGE_TUF` | tuf (+ tuf-repository-init job) |
| `RELATED_IMAGE_TIMESTAMP_AUTHORITY` | tsa-server |
| `RELATED_IMAGE_REKOR_MONITOR` / `RELATED_IMAGE_CTLOG_MONITOR` | monitors (statefulsets, if enabled) |
| `RELATED_IMAGE_HTTP_SERVER` / `RELATED_IMAGE_CONSOLE_API` / `RELATED_IMAGE_CONSOLE_UI` | RHTAS console (if deployed) |

### Caveats

- **Do not** `oc set image` the component deployments directly — the
  operator enforces images via server-side apply (field manager
  `securesign-operator`) and reverts them on the next reconcile. Go through
  the operator's RELATED_IMAGE_* vars (via the CSV).
- **Do not** `oc set env` the *operator* deployment either — OLM reverts
  it (see above). Only the CSV patch sticks.
- The CSV is replaced on operator **upgrade** (subscription moves to a new
  CSV): the patch is dropped. For a POC either accept re-running the script
  after upgrades, or set `installPlanApproval: Manual` on the
  `rhtas-operator` subscription so upgrades never happen silently.
  `scripts/set-otel-images.sh` is idempotent — re-run it after any upgrade.

## OTel env vars (e.g. exporter endpoint) on RHTAS components

There is no CR field for env vars on the component main containers. Options:

1. **Bake defaults into the instrumented image** (`ENV` in the Dockerfile) —
   cleanest; the operator sets the command/args, so env is the only flexible
   channel.
2. **`oc set env` on the component deployments** (e.g.
   `oc set env -n rhtas deploy/fulcio-server OTEL_EXPORTER_OTLP_ENDPOINT=…`).
   This *does* survive operator reconciles — `env` is a name-keyed merge
   list and the operator's server-side apply only owns the items it sets
   itself — but it is lost whenever a component deployment is deleted and
   recreated (e.g. Securesign CR recreated). Persist it as a re-runnable
   patch script.
3. **Without custom images at all**: the `Securesign` CR supports
   per-component `initContainers` — on OpenShift 4.19 (k8s 1.32) an
   initContainer with `restartPolicy: Always` is a *native sidecar*, so an
   OTel collector sidecar could be injected per component via the CR.

The collector endpoint for this POC is
`http://tracing-collector.observability.svc.cluster.local:4317` (OTLP gRPC,
insecure — the COO-managed collector from Part 1 of INSTALL.md).

## Ready-made script

[`scripts/set-otel-images.sh`](../scripts/set-otel-images.sh) wraps both
mechanisms (plus the OTel env vars and fulcio workarounds). It is
idempotent and cluster-agnostic. **Run with no arguments it rolls out the
ghcr.io/miyunari `tracing-1` builds by default** (fulcio-server,
trillian-logserver, timestamp-server; rekor excluded until its ENTRYPOINT
is fixed, policy-controller pending):

```sh
scripts/set-otel-images.sh                 # default: roll out the tracing builds

# override individual components (any <COMPONENT>_IMAGE; empty = keep stock):
REKOR_IMAGE=ghcr.io/you/rekor-server:tracing-2 scripts/set-otel-images.sh
FULCIO_IMAGE= scripts/set-otel-images.sh   # keep stock fulcio this run

# only (re)apply the OTel env vars, keep all stock images:
USE_INSTRUMENTED_DEFAULTS=0 scripts/set-otel-images.sh
```

The policy-controller webhook image is also baked into
[`pre/05-policy-controller.yaml`](../pre/05-policy-controller.yaml) (CR
field, declarative); the RHTAS component defaults live only in the script
because the CSV patch must run after the operator is installed.

Supported component variables (matching the env-var table below):
`FULCIO`, `REKOR`, `REKOR_REDIS`, `BACKFILL_REDIS`, `TRILLIAN_LOG_SERVER`,
`TRILLIAN_LOG_SIGNER`, `TRILLIAN_DB`, `CREATETREE`, `TRILLIAN_NETCAT`,
`CTLOG`, `TUF`, `TIMESTAMP_AUTHORITY`, each suffixed `_IMAGE`. Override the
collector endpoint with `OTEL_ENDPOINT` if it is not the COO-managed one.

## Available instrumented images (ghcr.io/miyunari, tag `tracing-1`)

Built 2026-06-08 from the `tracing` branches of the miyunari forks
(patches: `go.opentelemetry.io/contrib` otelgrpc/otelhttp interceptors +
`sigstore/model-validation-operator/pkg/tracing` setup, gated behind a
`--tracing-enabled` / `--tracing.enabled` flag). These are the **defaults**
in `scripts/set-otel-images.sh`:

| Image | Digest | RHTAS launch compatibility |
|-------|--------|---------------------------|
| `ghcr.io/miyunari/fulcio-server:tracing-1` | `sha256:b3c61905…` | yes — operator passes `args: ["serve", …]`, image ENTRYPOINT is `[fulcio-server, serve]`; the doubled `serve` is an accepted extra positional (cobra has no Args restriction) |
| `ghcr.io/miyunari/trillian-logserver:tracing-1` | `sha256:00c9c709…` | yes — operator passes flags-only args, image ENTRYPOINT `[/trillian_log_server]` |
| `ghcr.io/miyunari/timestamp-server:tracing-1` | `sha256:b0bb8360…` | yes — operator sets the full `command: ["timestamp-server", "serve", …]` (binary via PATH) |
| `ghcr.io/miyunari/rekor-server:tracing-1` | `sha256:62b8a61d…` | **no** — no ENTRYPOINT; the operator's `args: ["serve", …]` would exec `serve`. Rebuild with `ENTRYPOINT ["/usr/local/bin/rekor-server"]`. Not a default until fixed. |
| `ghcr.io/miyunari/policy-controller-webhook:tracing-2` | `sha256:8ca4660f…` | yes — ko-style ENTRYPOINT `/ko-app/webhook`; the chart generates flags-only args. Deployed via the `PolicyController` CR (see above), not RELATED_IMAGE. |

Not yet built: ctlog, rekor (fixed).

**tuf / trillian-db / rekor-redis are not instrumentable** — the RHTAS tuf
is a static `ubi9/httpd-24` file server, the DB is MariaDB, redis is
redis. Client spans pointing at them (e.g. the webhook's periodic TUF
fetch) end without a server span; that is expected, not a broken trace.

### Enabling tracing in the instrumented builds (no args needed)

The operator owns the container args, but the builds read their flags via
viper `AutomaticEnv()`, so the enable flag can be flipped with an env var —
including ones with `-`/`.` in the name, which Kubernetes env vars legally
allow:

| Component | Enablement env var | Endpoint |
|-----------|--------------------|----------|
| fulcio-server | `FULCIO_SERVE_TRACING-ENABLED=true` | `OTEL_EXPORTER_OTLP_ENDPOINT` (SDK default; `tracing-endpoint` flag not needed) |
| rekor-server | `TRACING.ENABLED=true` | `OTEL_EXPORTER_OTLP_ENDPOINT` |
| tsa-server | `TRACING-ENABLED=true` | `OTEL_EXPORTER_OTLP_ENDPOINT` |

`tracing-insecure` defaults to true — matching the in-cluster collector.
`scripts/set-otel-images.sh` sets these automatically.

### Fulcio quirks when running the upstream build under RHTAS (solved)

Two version-skew issues between the June-2026 upstream build and the
RHTAS 1.5.1 operator, both bridged by env vars (the script sets them):

1. **`fileca-key-passwd must be set …`** (startup crash): upstream fulcio
   demands the fileca password flag be *set* (`viper.IsSet`), but the
   RHTAS operator passes `--fileca-key` without a password and its key is
   an unencrypted `EC PRIVATE KEY`. Fix: `FULCIO_SERVE_FILECA-KEY-PASSWD`
   with any non-empty dummy value — the password is only consulted for
   RFC-1423-encrypted PEMs, so it is ignored at key load.
2. **`error creating provider for issuer URL "https://kubernetes.default.svc"`**
   (log error, non-fatal): upstream validates OIDC issuers at config load;
   the in-cluster issuer entry does not match this ROSA cluster's actual
   issuer. The meta-issuer (`https://*.*.*.amazonaws.com/*`) covers the
   real issuer, so keyless signing against the ROSA issuer works. The
   `kubernetes.default.svc` entry in `pre/04-rhtas.yaml` only matters on
   self-managed clusters.

## Status

- Mechanisms verified against operator source code (Dec 2026) **and live**
  on a fresh ROSA 4.19.6 cluster (Dec 2026): the CSV patch rolls the
  operator and swaps fulcio-server / trillian-logserver / tsa-server to
  the `tracing-1` builds; the policy-controller webhook runs
  `ghcr.io/miyunari/policy-controller-webhook:tracing-2` via the CR.
  Component pods run, enforcement still denies unsigned images, and the
  OTel collector accepted their spans (traces visible in the console
  *Observe → Traces*). Direct operator-deployment patching reverted
  (OLM), documented above.
- Remaining: rekor-server ENTRYPOINT fix, ctlog build.
