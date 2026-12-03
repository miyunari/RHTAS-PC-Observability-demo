#!/usr/bin/env bash
# Wire the sigstore policy-controller to the RHTAS instance.
#
# Applies the two cluster-scoped CRs that connect admission control to
# RHTAS:
#   TrustRoot          - where to fetch TUF trust material (RHTAS TUF)
#   ClusterImagePolicy - keyless verification against RHTAS Fulcio/Rekor/TSA,
#                        pinned to the playground "signer" service account
#
# All cluster-specific values (service URLs, TUF root, OIDC issuer) are
# read from the cluster at run time, so this script is safe to re-run on
# any test cluster after pre/04..06 are applied.
#
# Usage: scripts/wire-policy-controller.sh
# Env overrides: RHTAS_NS, PLAYGROUND_NS, SIGNER_SA
set -euo pipefail

RHTAS_NS="${RHTAS_NS:-rhtas}"
PLAYGROUND_NS="${PLAYGROUND_NS:-playground}"
SIGNER_SA="${SIGNER_SA:-signer}"
TRUST_ROOT_NAME="${TRUST_ROOT_NAME:-rhtas-trust-root}"
CIP_NAME="${CIP_NAME:-rhtas-cluster-image-policy}"
WAIT_TIMEOUT_MIN="${WAIT_TIMEOUT_MIN:-15}"

say() { printf '\033[1m%s\033[0m\n' "$*"; }

# ---------------------------------------------------------------------------
# 1. Read the RHTAS service URLs (set by the RHTAS operator in status)
# ---------------------------------------------------------------------------
deadline=$(( $(date +%s) + WAIT_TIMEOUT_MIN * 60 ))

read_status_url() {
    local kind=$1
    oc -n "$RHTAS_NS" get "$kind" -o jsonpath='{.items[0].status.url}' 2>/dev/null
}

for kind in fulcio rekor tuf; do
    while :; do
        url="$(read_status_url "$kind")"
        if [ -n "$url" ]; then
            eval "${kind}_url=\$url"
            say "  ${kind} URL: $url"
            break
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            echo "Timed out waiting for ${kind}.status.url in namespace ${RHTAS_NS}" >&2
            echo "Is the Securesign instance healthy? Check: oc -n ${RHTAS_NS} get securesign,pods" >&2
            exit 1
        fi
        sleep 10
    done
done

# ---------------------------------------------------------------------------
# 2. Read trust material and cluster identity data
# ---------------------------------------------------------------------------
say "Fetching TUF root.json from ${tuf_url} ..."
TUF_ROOT_B64="$(curl -fsSL "${tuf_url}/root.json" | base64 -w0)"

# The cluster's service-account OIDC issuer (what Fulcio stamps into
# certificates when signing with projected SA tokens).
OIDC_ISSUER="$(oc get --raw /.well-known/openid-configuration \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["issuer"])')"
say "Cluster OIDC issuer: ${OIDC_ISSUER}"

# Stable identity of the signing service account.
OIDC_SUBJECT="https://kubernetes.io/namespaces/${PLAYGROUND_NS}/serviceaccounts/${SIGNER_SA}"
say "Accepted signing identity: ${OIDC_SUBJECT}"

# ---------------------------------------------------------------------------
# 3. Apply TrustRoot (TUF mirror + root of trust)
# ---------------------------------------------------------------------------
say "Applying TrustRoot ${TRUST_ROOT_NAME} ..."
oc apply -f - <<EOF
apiVersion: policy.sigstore.dev/v1alpha1
kind: TrustRoot
metadata:
  name: ${TRUST_ROOT_NAME}
spec:
  remote:
    mirror: ${tuf_url}
    root: |
      ${TUF_ROOT_B64}
EOF

# ---------------------------------------------------------------------------
# 4. Apply ClusterImagePolicy (keyless: Fulcio + Rekor + TSA via TUF)
# ---------------------------------------------------------------------------
say "Applying ClusterImagePolicy ${CIP_NAME} ..."
oc apply -f - <<EOF
apiVersion: policy.sigstore.dev/v1beta1
kind: ClusterImagePolicy
metadata:
  name: ${CIP_NAME}
spec:
  images:
    - glob: "**"
  authorities:
    - keyless:
        url: ${fulcio_url}
        trustRootRef: ${TRUST_ROOT_NAME}
        identities:
          - issuer: ${OIDC_ISSUER}
            subject: ${OIDC_SUBJECT}
      ctlog:
        url: ${rekor_url}
        trustRootRef: ${TRUST_ROOT_NAME}
      rfc3161timestamp:
        trustRootRef: ${TRUST_ROOT_NAME}
EOF

say "Done. Namespaces labeled policy.rhtas.com/include=true now only admit"
say "images signed by ${OIDC_SUBJECT}."
say "Quick check: oc get trustroot ${TRUST_ROOT_NAME}; oc get clusterimagepolicy ${CIP_NAME}"
