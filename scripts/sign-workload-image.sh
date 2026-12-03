#!/usr/bin/env bash
# Sign an internal-registry image as playground/signer (keyless) and run
# an admission test in the policy-enforced playground namespace — the
# full sign -> verify -> admit round from the PoC's goal.
#
# What happens:
#   1. Resolves the digest of the cosign-tracing image (internal
#      registry, trace-signer namespace — built by pre/07).
#   2. Mints a long-lived token for SA playground/signer and builds
#      registry credentials from it (the signature manifest is pushed
#      into the image's repository).
#   3. Runs a one-shot signing Job (instrumented cosign, with tracing):
#      keyless cert from Fulcio, tlog entry in Rekor, RFC 3161 timestamp
#      from the TSA, signature pushed to the registry.
#   4. Starts a pod in playground running the signed image — the
#      policy-controller webhook must verify it against RHTAS and ADMIT
#      it (the negative path is covered by the policy-prober).
#
# Prereqs: pre/00..06, 07, 10 (tuf-otel for the continued traces),
# pre/12 (RBAC), scripts/wire-policy-controller.sh.
#
# Usage: scripts/sign-workload-image.sh
# Env overrides: TRACE_SIGNER_NS, PLAYGROUND_NS, SIGNER_SA, RHTAS_NS,
#                IMAGE_REF (defaults to the cosign-tracing ImageStream)
set -euo pipefail

TRACE_NS="${TRACE_SIGNER_NS:-trace-signer}"
PLAYGROUND_NS="${PLAYGROUND_NS:-playground}"
SIGNER_SA="${SIGNER_SA:-signer}"
RHTAS_NS="${RHTAS_NS:-rhtas}"
REGISTRY="image-registry.openshift-image-registry.svc:5000"
JOB_NAME="sign-workload-$(date +%s)"

say() { printf '\033[1m%s\033[0m\n' "$*"; }

# ---------------------------------------------------------------------------
# 1. Resolve the image to sign
# ---------------------------------------------------------------------------
if [ -z "${IMAGE_REF:-}" ]; then
    IMAGE_REF="$(oc -n "$TRACE_NS" get istag cosign-tracing:tracing \
        -o jsonpath='{.image.dockerImageReference}' 2>/dev/null || true)"
fi
if [ -z "$IMAGE_REF" ]; then
    echo "no IMAGE_REF and no cosign-tracing:tracing ImageStream — run pre/07's build first" >&2
    exit 1
fi
say "Signing image: ${IMAGE_REF}"

# ---------------------------------------------------------------------------
# 2. Credentials: long-lived playground/signer token
#    (identity for Fulcio + registry push creds for the signature)
# ---------------------------------------------------------------------------
say "Minting tokens for ${SIGNER_SA} in ${PLAYGROUND_NS} ..."
# Two tokens, two purposes:
#   - identity: audience "sigstore" (Fulcio validates aud == clientID)
#     via the TokenRequest API — note the CORE api path /api/v1/... (the
#     subresource is not under /apis/authentication.k8s.io).
#   - registry: classic secret-based long-lived token (registry auth does
#     a TokenReview, which audience-bound tokens fail).
SIGNER_TOKEN="$(printf '%s' '{"apiVersion":"authentication.k8s.io/v1","kind":"TokenRequest","spec":{"audiences":["sigstore"],"expirationSeconds":86400}}' \
    | oc create --raw "/api/v1/namespaces/${PLAYGROUND_NS}/serviceaccounts/${SIGNER_SA}/token" -f - \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["status"]["token"])')"
[ -n "$SIGNER_TOKEN" ] || { echo "failed to request sigstore-audience token" >&2; exit 1; }

oc -n "$PLAYGROUND_NS" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: signer-longterm-token
  annotations:
    kubernetes.io/service-account.name: ${SIGNER_SA}
type: kubernetes.io/service-account-token
EOF
for i in $(seq 1 30); do
    REG_TOKEN="$(oc -n "$PLAYGROUND_NS" get secret signer-longterm-token \
        -o jsonpath='{.data.token}' 2>/dev/null | base64 -d)" && [ -n "$REG_TOKEN" ] && break
    sleep 2
done
[ -n "${REG_TOKEN:-}" ] || { echo "failed to mint signer registry token" >&2; exit 1; }
DOCKER_AUTH="$(printf 'unused:%s' "$REG_TOKEN" | base64 -w0)"

oc -n "$TRACE_NS" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: signer-regcred
type: kubernetes.io/dockerconfigjson
stringData:
  .dockerconfigjson: |
    {"auths":{"${REGISTRY}":{"auth":"${DOCKER_AUTH}"}}}
EOF
oc -n "$TRACE_NS" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: signer-token
type: Opaque
stringData:
  signer-token: "${SIGNER_TOKEN}"
EOF

# The webhook (Go) must trust the internal registry's service-CA cert to
# resolve image digests and fetch signature manifests (name-keyed env
# merge — survives operator reconciles).
say "Ensuring webhook trusts the internal registry (SSL_CERT_FILE) ..."
oc -n policy-controller-operator set env deploy/policy-controller-webhook \
    SSL_CERT_FILE=/var/run/secrets/kubernetes.io/serviceaccount/service-ca.crt >/dev/null
oc -n policy-controller-operator rollout status deploy/policy-controller-webhook --timeout=180s >/dev/null

# ---------------------------------------------------------------------------
# 3. Signing job (instrumented cosign, traces included)
# ---------------------------------------------------------------------------
say "Running signing job ${JOB_NAME} ..."
oc -n "$TRACE_NS" delete job "$JOB_NAME" --ignore-not-found >/dev/null
oc -n "$TRACE_NS" create -f - >/dev/null <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: ${JOB_NAME}
spec:
  backoffLimit: 1
  activeDeadlineSeconds: 300
  template:
    spec:
      restartPolicy: Never
      initContainers:
        # Fetch the RHTAS TUF root: cosign must verify the tlog entry
        # against the PRIVATE stack's keys, so it needs to be initialized
        # with our TUF repository (default = public sigstore keys -> the
        # inclusion check fails with "not enough verified log entries").
        - name: fetch-tuf-root
          image: curlimages/curl
          command: ["/bin/sh", "-c"]
          args:
            - curl -fsSL http://tuf.${RHTAS_NS}.svc/root.json -o /tuf/root.json && test -s /tuf/root.json
          volumeMounts:
            - name: tuf
              mountPath: /tuf
      containers:
        - name: cosign
          image: cosign-tracing:tracing
          command: ["/bin/sh", "-c"]
          args:
            # The image must be built from a fork checkout that includes
            # the tracingTransport fix (internal/tracing.BaseTransport) —
            # the upstream tracing branch panics in the registry client
            # during image signing. The binary-source BuildConfig in
            # pre/07 builds the fixed fork.
            - |
              cosign initialize --mirror http://tuf.${RHTAS_NS}.svc --root /tuf/root.json
              exec cosign \
                --tracing-enabled \
                --tracing-endpoint tracing-collector.observability.svc.cluster.local:4317 \
                --tracing-insecure \
                sign \
                --use-signing-config=false \
                --new-bundle-format=false \
                --yes \
                --fulcio-url http://fulcio-server.${RHTAS_NS}.svc.cluster.local:80 \
                --rekor-url http://rekor-server.${RHTAS_NS}.svc.cluster.local:80 \
                --timestamp-server-url http://tsa-server.${RHTAS_NS}.svc.cluster.local:3000/api/v1/timestamp \
                --identity-token "\$(cat /token/signer-token)" \
                ${IMAGE_REF}
          env:
            - name: DOCKER_CONFIG
              value: /dockercfg
            - name: HOME
              value: /tmp
            - name: SSL_CERT_FILE
              value: /var/run/secrets/kubernetes.io/serviceaccount/service-ca.crt
            # OpenShift's integrated registry rejects OCI-index signature
            # manifests (Image validation requires os/arch on every entry).
            # Docker media types produce a plain manifest instead.
            - name: COSIGN_DOCKER_MEDIA_TYPES
              value: "1"
          volumeMounts:
            - name: dockercfg
              mountPath: /dockercfg
              readOnly: true
            - name: token
              mountPath: /token
              readOnly: true
            - name: tuf
              mountPath: /tuf
              readOnly: true
      volumes:
        - name: dockercfg
          secret:
            secretName: signer-regcred
            items: [{key: .dockerconfigjson, path: config.json}]
        - name: token
          secret:
            secretName: signer-token
        - name: tuf
          emptyDir: {}
EOF

oc -n "$TRACE_NS" wait --for=condition=complete "job/${JOB_NAME}" --timeout=300s
say "Signed. Signature stored in the image repository (tag sha256-*.sig)."

# ---------------------------------------------------------------------------
# 4. Admission test: run the signed image in the policy-enforced ns
# ---------------------------------------------------------------------------
say "Starting signed pod in ${PLAYGROUND_NS} (must be ADMITTED) ..."
oc -n "$PLAYGROUND_NS" delete pod signed-test --ignore-not-found >/dev/null
oc -n "$PLAYGROUND_NS" run signed-test --restart=Never \
    --image "${IMAGE_REF}" --command -- sleep 60 >/dev/null
oc -n "$PLAYGROUND_NS" wait --for=condition=ready pod/signed-test --timeout=180s
say "Pod signed-test is RUNNING — admitted by keyless verification!"

say "Check the traces (Observe → Traces):"
say "  { resource.service.name = \"policy-controller-webhook\" }"
say "The admission trace should contain the registry lookups, the TUF"
say "trust-material fetch (continued into the tuf server by pre/10), and"
say "the Fulcio/Rekor verification spans."
